import Foundation

/// What moving out wrote.
public struct ExportReport: Sendable, Hashable {
  /// The new folder that has everything.
  public var folder: URL
  public var torrentFiles: Int
  /// Transfers without a torrent file yet, which are only in the list of links.
  public var linksOnly: Int
  public var problems: [String] = []
}

/// Moving out: every transfer's torrent file, with the trackers it has now, a list of their magnet links that other apps can
/// read, and a list of everything about them for a spreadsheet.
extension TorrentSession {
  /// Writes into a new folder inside `folder`, so that nothing there is replaced.
  /// - Parameter ids: The transfers, or all of them.
  public func exportTransfers(_ ids: [TorrentID]? = nil, to folder: URL, progress: @escaping @Sendable (BackupProgress) -> Void = { _ in }) async throws
    -> ExportReport
  {
    let chosen = ids.map { wanted in order.filter { wanted.contains($0) } } ?? order
    let target = try await Self.offActor { try Self.newFolder(in: folder) }
    var report = ExportReport(folder: target, torrentFiles: 0, linksOnly: 0)
    var used = Set<String>()
    var files: [(name: String, data: Data)] = []
    var links: [String] = []
    var rows = [Self.csvHeader]
    let names = Dictionary(configuration.categories.categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    func flush(_ batch: [(name: String, data: Data)]) async throws {
      try await Self.offActor {
        for file in batch { try file.data.write(to: target.appending(path: file.name, directoryHint: .notDirectory), options: .withoutOverwriting) }
      }
    }
    for (index, id) in chosen.enumerated() {
      if Task.isCancelled { throw BackupError.cancelled }
      guard let controller = controllers[id] else { continue }
      let snapshot = await controller.snapshot()
      let state = await controller.backupState()
      var fileName = ""
      if let data = state.metainfo, var metainfo = try? Metainfo(data: data) {
        if !state.resume.trackers.isEmpty { metainfo.trackerTiers = state.resume.trackers }
        // Logins in trackers' addresses never leave Swirl except for the tracker itself.
        metainfo.trackerTiers = metainfo.trackerTiers.map { $0.map(TrackerURL.withoutLogin) }
        fileName = Self.unique("\(snapshot.name) [\(id.rawValue.prefix(8))].torrent", &used)
        files.append((fileName, metainfo.encoded()))
        report.torrentFiles += 1
      } else {
        report.linksOnly += 1
      }
      links.append(snapshot.magnetURI)
      rows.append(Self.csvRow(snapshot, category: snapshot.category.flatMap { names[$0] }, trackers: state.resume.trackers, torrentFile: fileName))
      if files.count >= 64 {
        try await flush(files)
        files = []
        progress(BackupProgress(stage: .exporting, done: index + 1, total: chosen.count, item: snapshot.name))
      }
    }
    try await flush(files)
    let list = Data((rows.joined(separator: "\r\n") + "\r\n").utf8)
    let magnets = Data((links.joined(separator: "\n") + (links.isEmpty ? "" : "\n")).utf8)
    let listName = Self.unique(String(localized: "Transfers") + ".csv", &used)
    let linksName = Self.unique(String(localized: "Magnet Links") + ".txt", &used)
    try await Self.offActor {
      try list.write(to: target.appending(path: listName, directoryHint: .notDirectory), options: .withoutOverwriting)
      try magnets.write(to: target.appending(path: linksName, directoryHint: .notDirectory), options: .withoutOverwriting)
    }
    progress(BackupProgress(stage: .exporting, done: chosen.count, total: chosen.count))
    return report
  }

  /// "Swirl Transfers 2026-03-29 14.05", with a number when that's taken.
  static func newFolder(in folder: URL) throws -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH.mm"
    let base = String(localized: "Swirl Transfers") + " " + formatter.string(from: Date())
    let files = FileManager.default
    for number in 1...1_000 {
      let name = number == 1 ? base : "\(base) \(number)"
      let url = folder.appending(path: PathSanitizer.component(name) ?? "Swirl", directoryHint: .isDirectory)
      guard !files.fileExists(atPath: url.path) else { continue }
      do {
        try files.createDirectory(at: url, withIntermediateDirectories: false)
        return url
      } catch let error as CocoaError where error.code == .fileWriteFileExists {
        continue
      }
    }
    throw BackupError.io(String(localized: "The folder can’t be written to."))
  }

  /// A file name that's safe, and isn't in the folder already, also when capital letters are all that differ.
  static func unique(_ name: String, _ used: inout Set<String>) -> String {
    let safe = PathSanitizer.component(name) ?? "Torrent"
    let ending = (safe as NSString).pathExtension, stem = (safe as NSString).deletingPathExtension
    var candidate = safe
    var number = 2
    while !used.insert(candidate.lowercased()).inserted {
      candidate = ending.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ending)"
      number += 1
    }
    return candidate
  }

  static let csvHeader = [
    "Name", "Info hash v1", "Info hash v2", "Size", "Progress", "State", "Downloaded", "Uploaded", "Ratio", "Added", "Completed", "Folder", "Cloud",
    "Category", "Labels", "Trackers", "Magnet link", "Torrent file",
  ].joined(separator: ",")

  /// One transfer as a row. Names come from torrent files, so a cell that a spreadsheet would run as a formula is kept as
  /// text.
  static func csvRow(_ snapshot: TorrentSnapshot, category: String?, trackers: [[String]], torrentFile: String) -> String {
    let dates = ISO8601DateFormatter()
    let cells = [
      snapshot.name, snapshot.infoHashV1 ?? "", snapshot.infoHashV2 ?? "", String(snapshot.totalSize), String(format: "%.1f%%", snapshot.progress * 100),
      snapshot.activity.rawValue, String(snapshot.downloadedTotal), String(snapshot.uploadedTotal), String(format: "%.3f", snapshot.ratio),
      dates.string(from: snapshot.addedDate), snapshot.completedDate.map { dates.string(from: $0) } ?? "", snapshot.destination == nil ? snapshot.savePath : "",
      snapshot.destination ?? "", category ?? "", snapshot.labels.joined(separator: "; "), trackers.flatMap { $0 }.map(TrackerURL.withoutLogin).joined(separator: " "),
      snapshot.magnetURI,
      torrentFile,
    ]
    return cells.map(TransferHistory.cell).joined(separator: ",")
  }
}
