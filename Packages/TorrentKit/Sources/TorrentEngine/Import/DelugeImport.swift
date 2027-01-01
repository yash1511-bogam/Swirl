import Foundation

/// Deluge's list, in the folder `state` of its configuration: `torrents.state`, a Python pickle of a `TorrentManagerState`
/// with a `TorrentState` for each transfer, and `torrents.fastresume`, a bencoded dictionary of libtorrent's resume data
/// by hash, with each torrent file beside them (`<hash>.torrent`). Both have a `.bak` from the save before. Deluge 2 writes
/// the pickle with protocol 2, Deluge 1.3 with protocol 0. The Label plugin keeps the labels in `label.conf`.
enum DelugeImport {
  static let managerClass = "deluge.core.torrentmanager.TorrentManagerState"

  static func scan(_ picked: URL) throws -> ImportScan {
    let (config, state) = folders(picked)
    let root = try readState(state)
    guard case .object(let name, _) = root, name == managerClass, let torrents = root["torrents"]?.items else {
      throw ImportError.unreadable("torrents.state")
    }
    let resumes = readFastresume(state)
    let labels = readLabels(config)
    var scan = ImportScan(client: .deluge, folder: state)
    var total = 0
    for (position, entry) in torrents.enumerated() {
      do {
        var transfer = try read(entry, state: state, resumes: resumes, total: &total)
        if let label = labels[hashText(entry)] ?? labels[transfer.id.rawValue] { transfer.category = label }
        if transfer.queuePosition == nil { transfer.queuePosition = torrents.count + position }
        scan.transfers.append(transfer)
      } catch {
        scan.problems.append(error.localizedDescription)
      }
    }
    scan.transfers = QBittorrentImport.ordered(scan.transfers)
    return scan
  }

  /// The configuration's folder and the one with the state in it, from either of them.
  static func folders(_ picked: URL) -> (config: URL, state: URL) {
    let files = FileManager.default
    let inside = picked.appending(path: "state", directoryHint: .isDirectory)
    if files.fileExists(atPath: inside.appending(path: "torrents.state").path) || files.fileExists(atPath: inside.appending(path: "torrents.fastresume").path) {
      return (picked, inside)
    }
    return (picked.deletingLastPathComponent(), picked)
  }

  /// The state, or the one from the save before when it's damaged.
  static func readState(_ folder: URL) throws -> PickleValue {
    var failure: (any Error)?
    for name in ["torrents.state", "torrents.state.bak"] {
      let url = folder.appending(path: name, directoryHint: .notDirectory)
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      do {
        return try PickleReader.read(try ImportFiles.read(url, limit: ImportFiles.maximumList))
      } catch let error as ImportError {
        failure = error
      } catch {
        failure = ImportError.unreadable(name)
      }
    }
    throw failure ?? ImportError.notFound(.deluge)
  }

  /// libtorrent's resume data by hash. Each value is bencoded once more inside, or a dictionary in some versions.
  static func readFastresume(_ folder: URL) -> [String: BencodeValue] {
    for name in ["torrents.fastresume", "torrents.fastresume.bak"] {
      let url = folder.appending(path: name, directoryHint: .notDirectory)
      guard let data = try? ImportFiles.read(url, limit: ImportFiles.maximumList), let all = try? ImportFiles.bencode(data), let entries = all.dictionary
      else { continue }
      var result: [String: BencodeValue] = [:]
      for (key, value) in entries {
        guard let id = String(data: key, encoding: .utf8)?.lowercased() else { continue }
        if let inner = value.data, let decoded = try? ImportFiles.bencode(inner), decoded.dictionary != nil {
          result[id] = decoded
        } else if value.dictionary != nil {
          result[id] = value
        }
      }
      return result
    }
    return [:]
  }

  /// The Label plugin's label for each transfer, by hash. Deluge's files are a JSON object with their version, then one
  /// with the values.
  static func readLabels(_ folder: URL) -> [String: String] {
    guard let data = try? ImportFiles.read(folder.appending(path: "label.conf"), limit: 16 << 20), let values = configValues(data),
      let labels = values["torrent_labels"] as? [String: Any]
    else { return [:] }
    var result: [String: String] = [:]
    for (id, label) in labels.prefix(ImportFiles.maximumFiles) {
      if let label = label as? String, !label.isEmpty { result[id.lowercased()] = label }
    }
    return result
  }

  /// The second of the two JSON objects in one of Deluge's configuration files.
  static func configValues(_ data: Data) -> [String: Any]? {
    var depth = 0
    var inString = false
    var escaped = false
    for (offset, byte) in data.enumerated() {
      if inString {
        if escaped { escaped = false } else if byte == 0x5C { escaped = true } else if byte == 0x22 { inString = false }
        continue
      }
      switch byte {
      case 0x22: inString = true
      case 0x7B: depth += 1
      case 0x7D:
        depth -= 1
        if depth == 0 {
          let rest = data.dropFirst(offset + 1)
          return (try? JSONSerialization.jsonObject(with: Data(rest))) as? [String: Any]
        }
      default: break
      }
      guard depth >= 0, depth < 64 else { return nil }
    }
    return nil
  }

  static func hashText(_ entry: PickleValue) -> String { entry["torrent_id"]?.text?.lowercased() ?? "" }

  static func read(_ entry: PickleValue, state: URL, resumes: [String: BencodeValue], total: inout Int) throws -> ImportedTransfer {
    let hash = hashText(entry)
    guard hash.count == 40 || hash.count == 64, Data(hexString: hash) != nil else { throw ImportError.unreadable("torrents.state") }
    let resume = resumes[hash] ?? .dictionary([:])
    let trackers = trackerTiers(entry["trackers"]) ?? ImportFiles.trackers((resume["trackers"]?.list ?? []).map { ($0.list ?? []).compactMap(\.anyText) })
    var metainfo: Data?
    var info: TorrentInfo?
    let torrentURL = state.appending(path: "\(hash).torrent", directoryHint: .notDirectory)
    if FileManager.default.fileExists(atPath: torrentURL.path) {
      let file = try ImportFiles.read(torrentURL)
      total += file.count
      guard total <= ImportFiles.maximumTotal else { throw ImportError.tooLarge(torrentURL.lastPathComponent) }
      guard let parsed = try? Metainfo(data: file) else { throw ImportError.unreadable(torrentURL.lastPathComponent) }
      metainfo = file
      info = parsed.info
    }
    let id: TorrentID
    var magnet: String?
    if let info {
      // Deluge names a transfer by its torrent's hash, so they have to be the same.
      guard info.infoHashes.v1?.hexString == hash || info.infoHashes.id.rawValue == hash || info.infoHashes.v2?.prefix(20).hexString == hash else {
        throw ImportError.unreadable(torrentURL.lastPathComponent)
      }
      id = info.infoHashes.id
    } else {
      guard let text = entry["magnet"]?.text, let link = try? MagnetLink(text) else {
        throw ImportError.unreadable("\(entry["name"]?.text ?? hash).torrent")
      }
      id = link.infoHashes.id
      magnet = link.uri
    }
    let savePath = entry["save_path"]?.text ?? resume["save_path"]?.anyText ?? ""
    var transfer = ImportedTransfer(id: id, name: info?.name ?? entry["name"]?.text ?? id.rawValue, folder: savePath)
    transfer.metainfo = metainfo
    transfer.magnet = magnet
    transfer.trackers = trackers
    if let info {
      transfer.size = info.totalSize
      transfer.isPrivate = info.isPrivate
      transfer.isMultiFile = info.isMultiFile
      var fits = true
      if let mapped = resume["mapped_files"]?.list, !mapped.isEmpty {
        if let paths = ImportLayout.libtorrentPaths(mapped, info: info)?.paths, let layout = ImportLayout.layout(paths, info: info) {
          transfer.folderName = layout.folderName
          transfer.renames = layout.renames
        } else {
          fits = false
          transfer.notes.append(String(localized: "Its files aren’t in a folder of their own, so it starts again in one."))
        }
      }
      if fits, let pieces = resume["pieces"]?.data {
        transfer.have = PieceBits.libtorrent(pieces, count: info.pieceCount, fileVersion: resume["file-version"]?.integer)
      }
      if let list = entry["file_priorities"]?.items, !list.isEmpty {
        // Deluge 1.3 ran on Python 2, whose text was bytes. It counted 1 as normal, 2 as high and 5 as the highest, and files
        // nobody chose for have the normal of the libtorrent it ran with, 1 or 4.
        let isDelugeOne = entry["torrent_id"]?.isBytes == true
        let values = list.map { item -> FilePriority in
          guard isDelugeOne else { return ImportLayout.libtorrentPriority(item.integer ?? 4) }
          switch item.integer ?? 1 {
          case ...0: return .skip
          case 1, 4: return .normal
          case 2, 3: return .high
          default: return .highest
          }
        }
        transfer.filePriorities = ImportLayout.priorities(values, info: info)
        if transfer.filePriorities == nil { transfer.notes.append(String(localized: "Its choice of files didn’t fit the torrent, so all of them are chosen.")) }
      }
    }
    let isPaused = entry["paused"]?.flag ?? false, isManaged = entry["auto_managed"]?.flag ?? true
    transfer.state = isPaused ? .paused : (isManaged ? .active : .forced)
    transfer.isSequential = entry["sequential_download"]?.flag ?? (resume["sequential_download"]?.integer == 1)
    // Deluge's limits are in KiB/s, with -1 for none.
    transfer.downloadLimit = entry["max_download_speed"]?.number.flatMap { $0 > 0 ? ImportFiles.speed(Int64(min($0, 1e12) * 1024)) : nil }
    transfer.uploadLimit = entry["max_upload_speed"]?.number.flatMap { $0 > 0 ? ImportFiles.speed(Int64(min($0, 1e12) * 1024)) : nil }
    if let stops = entry["stop_at_ratio"]?.flag {
      let ratio = entry["stop_ratio"]?.number.map { ImportedLimit.value(min(max($0, 0), 1_000_000)) } ?? ImportedLimit.general
      transfer.ratioLimit = stops ? ratio : .unlimited
    }
    if let position = entry["queue"]?.integer, position >= 0 { transfer.queuePosition = Int(clamping: position) }
    transfer.added = ImportFiles.date(resume["added_time"]?.integer)
    let isFinished = entry["is_finished"]?.flag == true || transfer.have?.isComplete == true
    if isFinished { transfer.completed = ImportFiles.date(resume["completed_time"]?.integer) }
    transfer.uploaded = ImportFiles.amount(resume["total_uploaded"]?.integer)
    transfer.downloaded = ImportFiles.amount(resume["total_downloaded"]?.integer)
    transfer.seedingSeconds = Double(ImportFiles.amount(resume["seeding_time"]?.integer))
    transfer.activeSeconds = Double(ImportFiles.amount(resume["active_time"]?.integer))
    if !isFinished, entry["move_completed"]?.flag == true, let finished = entry["move_completed_path"]?.text, !finished.isEmpty {
      transfer.finishedFolder = finished
    }
    return transfer
  }

  /// Deluge's trackers: a list of dictionaries with a URL and a tier each.
  static func trackerTiers(_ value: PickleValue?) -> [[String]]? {
    guard let items = value?.items, !items.isEmpty else { return nil }
    var tiers: [Int64: [String]] = [:]
    for item in items.prefix(200) {
      guard let url = item["url"]?.text else { continue }
      tiers[min(max(item["tier"]?.integer ?? 0, 0), 100), default: []].append(url)
    }
    return ImportFiles.trackers(tiers.keys.sorted().compactMap { tiers[$0] })
  }
}
