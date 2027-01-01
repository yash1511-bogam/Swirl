import Foundation

/// µTorrent's list: `resume.dat`, a bencoded dictionary with one entry for each transfer, under the name of its torrent file
/// in µTorrent's folder, besides a few of its own (`.fileguard`, `rec`). An entry's `path` is where its content is: the
/// folder of a torrent with several files, or the file itself. Its progress is a bitfield with the first piece in the lowest
/// bit of each byte. Paths are mostly Windows', so they need a folder on this device.
enum MicroTorrentImport {
  static func scan(_ picked: URL) throws -> ImportScan {
    let folder = picked.lastPathComponent.lowercased() == "resume.dat" ? picked.deletingLastPathComponent() : picked
    var root: BencodeValue?
    for name in ["resume.dat", "resume.dat.old"] {
      let url = folder.appending(path: name, directoryHint: .notDirectory)
      if FileManager.default.fileExists(atPath: url.path), let read = try? ImportFiles.read(url, limit: ImportFiles.maximumList),
        let value = try? ImportFiles.bencode(read), value.dictionary != nil
      {
        root = value
        break
      }
    }
    guard let root else {
      if FileManager.default.fileExists(atPath: folder.appending(path: "resume.dat").path) { throw ImportError.unreadable("resume.dat") }
      throw ImportError.notFound(.uTorrent)
    }
    var scan = ImportScan(client: .uTorrent, folder: folder)
    var total = 0
    let entries = (root.dictionary ?? [:]).sorted { $0.key.lexicographicallyPrecedes($1.key) }
    for (key, value) in entries.prefix(ImportFiles.maximumFiles) {
      guard let name = String(data: key, encoding: .utf8) ?? String(data: key, encoding: .isoLatin1), !name.hasPrefix("."), name != "rec",
        value.dictionary != nil, value["info"]?.data?.count == 20
      else { continue }
      do {
        scan.transfers.append(try read(value, torrentName: name, folder: folder, total: &total))
      } catch {
        scan.problems.append(error.localizedDescription)
      }
    }
    scan.transfers = QBittorrentImport.ordered(scan.transfers)
    return scan
  }

  static func read(_ entry: BencodeValue, torrentName: String, folder: URL, total: inout Int) throws -> ImportedTransfer {
    // The torrent file's name is a path in µTorrent's folder, which may not lead out of it.
    let parts = ImportFiles.parts(torrentName).compactMap(PathSanitizer.component)
    guard let last = parts.last else { throw ImportError.unreadable(torrentName) }
    var torrentURL = parts.reduce(folder) { $0.appending(path: $1) }
    // A full path, from where µTorrent was set to keep them too, has its copy in µTorrent's own folder.
    if parts.count > 1, !FileManager.default.fileExists(atPath: torrentURL.path) { torrentURL = folder.appending(path: last) }
    let file = try ImportFiles.read(torrentURL)
    total += file.count
    guard total <= ImportFiles.maximumTotal else { throw ImportError.tooLarge(torrentName) }
    guard let metainfo = try? Metainfo(data: file), metainfo.info.infoHashes.v1 == entry["info"]?.data else { throw ImportError.unreadable(torrentName) }
    let info = metainfo.info
    let path = entry["path"]?.anyText ?? ""
    let content = ImportFiles.parts(path)
    var transfer = ImportedTransfer(id: info.infoHashes.id, name: info.name, folder: ImportFiles.parent(of: path))
    transfer.metainfo = file
    transfer.size = info.totalSize
    transfer.isPrivate = info.isPrivate
    transfer.isMultiFile = info.isMultiFile
    // µTorrent adds ".!ut" to unfinished files unless that's turned off, which its list doesn't say. Either name is found.
    transfer.partEnding = ".!ut"
    let contentName = content.last.flatMap(PathSanitizer.component)
    if let contentName, contentName != info.name {
      if info.isMultiFile { transfer.folderName = contentName } else { transfer.renames[0] = [contentName] }
    }
    // Files that were put somewhere else, with their full paths. Those inside the content's folder keep their place.
    if info.isMultiFile, let targets = entry["targets"]?.list {
      let root = content.map { $0.lowercased() }
      var outside = false
      for target in targets.prefix(info.files.count) {
        guard let index = target[0]?.int, info.files.indices.contains(index), let raw = target[1]?.anyText else { continue }
        let place = ImportFiles.parts(raw)
        if place.count > root.count, Array(place.prefix(root.count).map { $0.lowercased() }) == root {
          let inside = PathSanitizer.path(Array(place.dropFirst(root.count)))
          if !inside.isEmpty { transfer.renames[index] = inside }
        } else {
          outside = true
        }
      }
      if outside { transfer.notes.append(String(localized: "Some of its files were moved out of its folder, so they’re downloaded again there.")) }
    }
    if let have = entry["have"]?.data { transfer.have = PieceBits.lowFirst(have, count: info.pieceCount) }
    if let priorities = entry["prio"]?.data, !priorities.isEmpty {
      let values = priorities.map { level -> FilePriority in
        switch level {
        case 1...4: .low
        case 5...8: .normal
        case 9...15: .high
        default: .skip
        }
      }
      transfer.filePriorities = ImportLayout.priorities(values, info: info)
      if transfer.filePriorities == nil { transfer.notes.append(String(localized: "Its choice of files didn’t fit the torrent, so all of them are chosen.")) }
    }
    switch entry["started"]?.integer {
    case 0: transfer.state = .stopped
    case 1: transfer.state = .forced
    default: transfer.state = .active
    }
    if entry["paused"]?.integer == 1 { transfer.state = .paused }
    transfer.added = ImportFiles.date(entry["added_on"]?.integer)
    if transfer.have?.isComplete == true { transfer.completed = ImportFiles.date(entry["completed_on"]?.integer) }
    transfer.downloaded = ImportFiles.amount(entry["downloaded"]?.integer)
    transfer.uploaded = ImportFiles.amount(entry["uploaded"]?.integer)
    transfer.activeSeconds = Double(ImportFiles.amount(entry["runtime"]?.integer))
    transfer.seedingSeconds = Double(ImportFiles.amount(entry["seedtime"]?.integer))
    transfer.downloadLimit = ImportFiles.speed(entry["downspeed"]?.integer)
    transfer.uploadLimit = ImportFiles.speed(entry["upspeed"]?.integer)
    transfer.category = entry["label"]?.anyText.flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
    transfer.labels = ImportFiles.labels((entry["labels"]?.list ?? []).compactMap(\.anyText).filter { $0 != transfer.category })
    if let order = entry["order"]?.integer, order >= 0 { transfer.queuePosition = Int(clamping: order) }
    let tiers = (entry["trackers"]?.list ?? []).map { item -> [String] in
      if let tier = item.list { return tier.compactMap(\.anyText) }
      return item.anyText.map { [$0] } ?? []
    }
    transfer.trackers = ImportFiles.trackers(tiers)
    return transfer
  }
}
