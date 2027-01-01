import Foundation

/// Reading other apps' files: each one with a size limit, and nothing written.
enum ImportFiles {
  /// As large as a torrent file may be.
  static let maximumFile = LimitedLoader.torrentLimit
  /// A list of all transfers in one file, such as µTorrent's or Deluge's.
  static let maximumList = 256 << 20
  /// More files in a folder than any app keeps, so that a folder of millions isn't read to the end.
  static let maximumFiles = 200_000
  /// Torrent files together, so that a folder of huge ones can't fill the memory.
  static let maximumTotal = 4 << 30

  static func read(_ url: URL, limit: Int = maximumFile) throws -> Data {
    let name = url.lastPathComponent
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path), let size = attributes[.size] as? NSNumber else {
      throw ImportError.unreadable(name)
    }
    // Only a plain file: a link can lead anywhere, and a device never ends.
    guard (attributes[.type] as? FileAttributeType) == .typeRegular else { throw ImportError.unreadable(name) }
    guard size.int64Value <= Int64(limit) else { throw ImportError.tooLarge(name) }
    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= limit else { throw ImportError.unreadable(name) }
    return data
  }

  /// The files of a folder with one of these endings, in the order of their names. Folders inside aren't looked into.
  static func files(in folder: URL, ending endings: [String]) -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    let lowered = endings.map { "." + $0.lowercased() }
    return names.prefix(maximumFiles).filter { name in lowered.contains { name.lowercased().hasSuffix($0) } && !name.hasPrefix("._") }.sorted()
      .map { folder.appending(path: $0, directoryHint: .notDirectory) }
  }

  /// Bencoded data from another app, with tighter limits than a torrent file, since only its own small values matter.
  static func bencode(_ data: Data) throws -> BencodeValue {
    try Bencode.decode(data, limits: Bencode.Limits(maxDepth: 32, maxElements: 8_000_000))
  }

  /// A path that was written with Windows' backslashes or Unix' slashes, as its parts.
  static func parts(_ path: String) -> [String] { FolderMap.components(path) }

  /// The folder a path is in, with slashes.
  static func parent(of path: String) -> String {
    let normal = path.replacingOccurrences(of: "\\", with: "/")
    let trimmed = normal.hasSuffix("/") ? String(normal.dropLast()) : normal
    guard let slash = trimmed.lastIndex(of: "/") else { return "" }
    let folder = String(trimmed[trimmed.startIndex..<slash])
    // "C:" alone is the drive.
    return folder.hasSuffix(":") ? folder + "/" : (folder.isEmpty ? "/" : folder)
  }

  /// Seconds since 1970 that are a real date, from 1990 to a day after now.
  static func date(_ seconds: Int64?) -> Date? {
    guard let seconds, seconds > 631_152_000, Double(seconds) < Date().timeIntervalSince1970 + 86_400 else { return nil }
    return Date(timeIntervalSince1970: Double(seconds))
  }

  /// A count of bytes or seconds that can't be below zero, nor more than anything real.
  static func amount(_ value: Int64?) -> Int64 { min(max(value ?? 0, 0), 1 << 60) }

  /// A limit in bytes per second, nil for none.
  static func speed(_ value: Int64?) -> Int? {
    guard let value, value > 0 else { return nil }
    return Int(min(value, 1 << 40))
  }

  /// Labels that fit in Swirl: trimmed, without what only controls, no more than 50 of at most 100 characters each.
  static func labels(_ texts: [String]) -> [String] {
    var seen = Set<String>()
    return texts.map { TransferHistory.cleaned($0, length: 100).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(50).map { $0 }
  }

  /// Tiers of trackers, with only those that a torrent file could have too.
  static func trackers(_ tiers: [[String]]) -> [[String]] {
    var count = 0
    var result: [[String]] = []
    for tier in tiers.prefix(100) {
      let urls = tier.filter(TrackerURL.isPublic).prefix(max(0, 100 - count))
      count += urls.count
      if !urls.isEmpty { result.append(Array(urls)) }
    }
    return result
  }
}

extension BencodeValue {
  /// The first of these keys that's there, for apps that wrote the same thing under different names over the years.
  func any(_ keys: String...) -> BencodeValue? {
    for key in keys { if let value = self[key] { return value } }
    return nil
  }

  /// A number, also one that an app wrote as text, such as Transmission's ratios.
  var looseNumber: Double? {
    if let integer { return Double(integer) }
    if let text = string, let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite { return value }
    return nil
  }

  /// Text that isn't UTF-8 is read as Latin-1, as older apps on Windows wrote it.
  var anyText: String? { data.flatMap { String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .isoLatin1) } }
}

/// Which pieces a transfer has, from the ways other apps write that down.
enum PieceBits {
  /// libtorrent's resume data: one byte for each piece with bit 0 for having it (version 1 of the file), or one bit for each
  /// piece (version 2). The length says which, since both are written.
  static func libtorrent(_ data: Data, count: Int, fileVersion: Int64?) -> Bitfield? {
    if fileVersion != 2, data.count == count {
      var have = Bitfield(count: count)
      for (index, byte) in data.enumerated() where byte & 1 != 0 { have[index] = true }
      return have
    }
    return Bitfield(bytes: data, count: count)
  }

  /// The highest bit of the first byte for the first piece, as on the wire.
  static func highFirst(_ data: Data, count: Int) -> Bitfield? { Bitfield(bytes: data, count: count) }

  /// The lowest bit of the first byte for the first piece, as µTorrent writes it.
  static func lowFirst(_ data: Data, count: Int) -> Bitfield? {
    guard data.count == (count + 7) / 8 else { return nil }
    var have = Bitfield(count: count)
    for (byteIndex, byte) in data.enumerated() where byte != 0 {
      for bit in 0..<8 where byte & (1 << UInt8(bit)) != 0 {
        let piece = byteIndex * 8 + bit
        if piece < count { have[piece] = true }
      }
    }
    return have
  }

  /// Transmission's blocks of 16 KB: a piece is there when all of its blocks are.
  static func blocks(_ data: Data, info: TorrentInfo) -> Bitfield? {
    let blockSize: Int64 = 16 * 1024
    let span = info.spanLength
    let blockCount = Int((span + blockSize - 1) / blockSize)
    guard let blocks = Bitfield(bytes: data, count: blockCount) else { return nil }
    var have = Bitfield(count: info.pieceCount)
    for piece in 0..<info.pieceCount {
      let start = Int64(piece) * Int64(info.pieceLength)
      let end = min(start + Int64(info.pieceLength), span)
      guard end > start else { continue }
      let first = Int(start / blockSize), last = Int((end - 1) / blockSize)
      if (first...last).allSatisfy({ blocks[$0] }) { have[piece] = true }
    }
    return have
  }
}

/// How the files of a torrent are on disk in another app, in Swirl's terms.
enum ImportLayout {
  /// Priorities in the other app's numbering, which counts padding files or doesn't.
  static func priorities(_ values: [FilePriority], info: TorrentInfo) -> [FilePriority]? {
    if values.count == info.files.count { return info.files.indices.map { info.files[$0].isPadding ? .skip : values[$0] } }
    let content = info.files.filter { !$0.isPadding }
    guard values.count == content.count else { return nil }
    var result = info.files.map { $0.isPadding ? FilePriority.skip : FilePriority.normal }
    for (ordinal, file) in content.enumerated() { result[file.index] = values[ordinal] }
    return result
  }

  /// libtorrent's priorities: 0 is skip, 1 to 3 low, 4 and 5 normal, 6 high and 7 the highest.
  static func libtorrentPriority(_ value: Int64) -> FilePriority {
    switch value {
    case ...0: .skip
    case 1...3: .low
    case 4...5: .normal
    case 6: .high
    default: .highest
    }
  }

  /// libtorrent's new paths of files (`mapped_files`), by the torrent's numbering with padding files: the list ends after the
  /// last file that has one, and has an empty path for each file before that has none. Those keep the torrent's own path
  /// here. An `ending` at the end of a path is taken off, as an app adds it to files that aren't complete yet.
  /// - Returns: A path for every file, and whether an ending was taken off.
  static func libtorrentPaths(_ mapped: [BencodeValue], info: TorrentInfo, ending: String? = nil) -> (paths: [[String]], hadEnding: Bool)? {
    guard mapped.count <= info.files.count else { return nil }
    var hadEnding = false
    let paths = info.files.indices.map { index -> [String] in
      var path = index < mapped.count ? ImportFiles.parts(mapped[index].anyText ?? "") : []
      guard let last = path.last else { return info.isMultiFile ? [info.name] + info.files[index].path : info.files[index].path }
      if let ending, last.count > ending.count, last.hasSuffix(ending) {
        path[path.count - 1] = String(last.dropLast(ending.count))
        hadEnding = true
      }
      return path
    }
    return (paths, hadEnding)
  }

  /// The paths of all files as the other app has them, from the folder the transfer is saved in, in the torrent's order. For
  /// a torrent with several files they all start with its folder, which can have another name. Each file can have another
  /// name too, but none can leave the folder, as Swirl keeps every transfer in a folder of its own.
  /// - Returns: The folder's name if it's not the torrent's, and the files whose paths aren't the torrent's, or nil when the
  ///   files can't be put like that.
  static func layout(_ paths: [[String]], info: TorrentInfo) -> (folderName: String?, renames: [Int: [String]])? {
    let indices = paths.count == info.files.count ? Array(info.files.indices) : info.files.filter { !$0.isPadding }.map(\.index)
    guard indices.count == paths.count else { return nil }
    var renames: [Int: [String]] = [:]
    if !info.isMultiFile {
      let path = PathSanitizer.path(paths.first ?? [])
      guard !path.isEmpty else { return nil }
      if path != info.files[0].path { renames[0] = path }
      return (nil, renames)
    }
    var folder: String?
    for (ordinal, index) in indices.enumerated() where !info.files[index].isPadding {
      let path = PathSanitizer.path(paths[ordinal])
      guard path.count >= 2 else { return nil }
      if folder == nil { folder = path[0] }
      guard path[0] == folder else { return nil }
      let inside = Array(path.dropFirst())
      if inside != info.files[index].path { renames[index] = inside }
    }
    guard let folder else { return nil }
    return (folder == info.name ? nil : folder, renames)
  }
}
