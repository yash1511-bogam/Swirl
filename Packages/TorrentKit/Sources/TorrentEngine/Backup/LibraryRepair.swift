import Foundation

/// Where a damaged library is rebuilt from, besides what's left of it.
public struct RepairSources: Sendable {
  /// Backups, newest first, such as the automatic copies. Transfers that are still missing come from them.
  public var backups: [BackupInspection] = []
  /// Folders with torrent files, looked into two folders deep.
  public var torrentFolders: [URL] = []
  /// Where transfers from torrent files have their files. The usual download folder is looked at too.
  public var dataFolders: [URL] = []

  public init() {}
}

/// What a repair did.
public struct RepairReport: Sendable, Hashable {
  /// Whether the library's file was damaged, and was put aside for a new one.
  public var wasDamaged = false
  /// Where the damaged file is now.
  public var setAside: URL?
  /// Transfers that were read from the library itself.
  public var fromLibrary = 0
  public var fromBackups = 0
  public var fromTorrentFiles = 0
  /// Rows of the library that couldn't be read at all.
  public var lost = 0
  public var details = RestoreReport()

  public init() {}
}

/// Rebuilding the library: what can still be read of it stays, a damaged file is put aside for a new one, and what's missing
/// comes from backups and torrent files, whose files are then looked for in the folders.
extension TorrentSession {
  /// Whether every page of the library can be read.
  public func libraryIsHealthy() async -> Bool { await database.isHealthy }

  public func repairLibrary(_ sources: RepairSources, progress: @escaping @Sendable (BackupProgress) -> Void = { _ in }) async throws -> RepairReport {
    var report = RepairReport()
    progress(BackupProgress(stage: .repairing))
    let downloads = configuration.downloadDirectory.path
    let salvaged = await database.salvage(downloadFolder: downloads)
    report.lost = salvaged.lost
    if await !database.isHealthy {
      // What runs now is kept, and goes into the new file with what could be read of the old one.
      var running: [(id: TorrentID, metainfo: Data?, rawInfo: Data?, resume: ResumeState)] = []
      for id in order {
        guard let controller = controllers[id] else { continue }
        let state = await controller.backupState()
        // A transfer that came from a magnet link has only its info dictionary, which would be lost here otherwise.
        var rawInfo: Data?
        if state.metainfo == nil { rawInfo = await controller.info?.rawInfo }
        running.append((id, state.metainfo, rawInfo, state.resume))
      }
      report.setAside = try await database.startOver()
      report.wasDamaged = true
      try await database.addAll(running)
      await saveTotals().value
    }
    // Rows that the library has but couldn't be read when it was opened.
    let rescued = salvaged.rows.filter { controllers[$0.id] == nil }.map {
      var arrival = Arrival(id: $0.id, metainfo: $0.metainfo, rawInfo: $0.rawInfo, resume: $0.resume)
      arrival.resume.cleanlyStopped = true
      return arrival
    }
    let before = report.details.added
    await takeIn(rescued, check: .quick, replaces: false, into: &report.details, progress: progress)
    report.fromLibrary = report.details.added - before
    for backup in sources.backups {
      if Task.isCancelled { throw BackupError.cancelled }
      var options = RestoreOptions()
      options.fallbackFolder = downloads
      let restored = try await restoreBackup(backup, options: options, progress: progress)
      report.fromBackups += restored.added
      report.details.added += restored.added
      report.details.checking += restored.checking
      report.details.withoutFiles += restored.withoutFiles
      report.details.ids += restored.ids
      for problem in restored.problems { report.details.note(problem) }
    }
    let found = try await Self.offActor { Self.torrentFiles(in: sources.torrentFolders) }
    let folders = sources.dataFolders.map(\.path) + [downloads]
    var arrivals: [Arrival] = []
    for (index, url) in found.enumerated() {
      if Task.isCancelled { throw BackupError.cancelled }
      guard let data = try? await Self.offActor({ try ImportFiles.read(url) }), let metainfo = try? Metainfo(data: data) else { continue }
      let id = metainfo.info.infoHashes.id
      guard controllers[id] == nil, !arrivals.contains(where: { $0.id == id }) else { continue }
      let name = metainfo.info.name
      let place = try await Self.offActor { folders.first { FileManager.default.fileExists(atPath: URL(filePath: $0, directoryHint: .isDirectory).appending(path: name).path) } }
      var resume = ResumeState(name: name, savePath: place ?? downloads)
      resume.trackers = metainfo.trackerTiers
      resume.userState = .paused
      resume.cleanlyStopped = true
      resume.ratioLimit = configuration.defaultRatioLimit
      resume.seedTimeLimitMinutes = configuration.defaultSeedTimeLimitMinutes
      arrivals.append(Arrival(id: id, metainfo: data, rawInfo: nil, resume: resume))
      if arrivals.count >= 32 {
        progress(BackupProgress(stage: .repairing, done: index + 1, total: found.count, item: name))
        let added = report.details.added
        await takeIn(arrivals, check: .quick, replaces: false, into: &report.details, progress: progress)
        report.fromTorrentFiles += report.details.added - added
        arrivals = []
      }
    }
    let added = report.details.added
    await takeIn(arrivals, check: .quick, replaces: false, into: &report.details, progress: progress)
    report.fromTorrentFiles += report.details.added - added
    hasReportedLibrary.withLock { $0 = false }
    requestQueueUpdate()
    return report
  }

  /// Torrent files in these folders and two folders down, at most 20,000 of them.
  static func torrentFiles(in folders: [URL]) -> [URL] {
    var result: [URL] = []
    var seen = Set<String>()
    func look(_ folder: URL, depth: Int) {
      guard depth <= 2, result.count < 20_000, let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
      for name in names.prefix(ImportFiles.maximumFiles).sorted() where !name.hasPrefix(".") {
        let url = folder.appending(path: name)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { continue }
        if isFolder.boolValue {
          look(url, depth: depth + 1)
        } else if name.lowercased().hasSuffix(".torrent"), seen.insert(url.standardizedFileURL.path).inserted {
          result.append(url)
          if result.count >= 20_000 { return }
        }
      }
    }
    for folder in folders { look(folder, depth: 0) }
    return result
  }
}
