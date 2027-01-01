import Foundation

/// Taking over other apps' transfers: their lists are read without changing them, shown first, and then added like a
/// backup's transfers, with their folders, labels, categories, totals, file choices and progress, after a look at the files.
extension TorrentSession {
  /// Reads another app's list from its folder, away from the session. Nothing there is changed.
  public static func scanImport(_ client: TorrentClient, at folder: URL) async throws -> ImportScan {
    try await Task.detached(priority: .userInitiated) { try ClientImport.scan(client, at: folder) }.value
  }

  /// What importing would do, before anything is done: where each transfer's files are looked for, whether something is
  /// there, and which ones are here already.
  public func previewImport(_ scan: ImportScan, options: ImportOptions) async -> [ImportPreviewItem] {
    let map = FolderMap(options.folders)
    let chosen = scan.transfers.filter { options.only?.contains($0.id) ?? true }
    let arrivals = chosen.map { arrival($0, options: options, map: map) }
    let found = await Task.detached(priority: .userInitiated) { arrivals.map(Self.hasContent) }.value
    return zip(chosen, zip(arrivals, found)).map { transfer, pair in
      let (arrival, isThere) = pair
      return ImportPreviewItem(
        id: transfer.id, name: transfer.name, folder: arrival.resume.savePath, isAlreadyHere: controllers[transfer.id] != nil, filesFound: isThere,
        size: transfer.size, progress: transfer.progress, category: arrival.resume.category?.id, labels: arrival.resume.labels, notes: transfer.notes)
    }
  }

  /// Takes over another app's transfers. Ones that are here already stay as they are.
  public func importTransfers(_ scan: ImportScan, options: ImportOptions, progress: @escaping @Sendable (BackupProgress) -> Void = { _ in }) async
    -> RestoreReport
  {
    let map = FolderMap(options.folders)
    var report = RestoreReport()
    let chosen = scan.transfers.filter { options.only?.contains($0.id) ?? true }
    for start in stride(from: 0, to: chosen.count, by: 64) {
      if Task.isCancelled {
        report.note(BackupError.cancelled.localizedDescription)
        break
      }
      let part = chosen[start..<min(start + 64, chosen.count)]
      progress(BackupProgress(stage: .adding, done: start, total: chosen.count, item: part.first?.name))
      await takeIn(part.map { arrival($0, options: options, map: map) }, check: options.check, replaces: false, into: &report, progress: progress)
    }
    progress(BackupProgress(stage: .adding, done: chosen.count, total: chosen.count))
    let added = Set(report.ids)
    for transfer in chosen where added.contains(transfer.id) {
      for note in transfer.notes { report.note(String(localized: "“\(transfer.name)”: \(note)")) }
    }
    return report
  }

  /// A transfer of another app in Swirl's terms, at its place on this device.
  func arrival(_ transfer: ImportedTransfer, options: ImportOptions, map: FolderMap) -> Arrival {
    let config = configuration
    let fallback = options.fallbackFolder ?? config.downloadDirectory.path
    func place(_ folder: String) -> String {
      if let mapped = map.map(folder) { return mapped }
      if !folder.isEmpty, !FolderMap.isWindowsPath(folder), FileManager.default.fileExists(atPath: folder) { return folder }
      return fallback
    }
    // The name of its content on disk: the folder of several files, or the single file.
    let name = transfer.folderName ?? (transfer.isMultiFile ? nil : transfer.renames[0]?.last) ?? transfer.name
    var resume = ResumeState(name: name, savePath: place(transfer.folder))
    resume.folder = transfer.folderName
    resume.renames = transfer.renames
    resume.partEnding = DiskSettings.cleanEnding(transfer.partEnding)
    if let have = transfer.have {
      resume.have = have.bytes
      resume.pieceCount = have.count
    }
    resume.filePriorities = transfer.filePriorities?.map(\.rawValue)
    resume.magnetURI = transfer.magnet
    switch transfer.state {
    case .active: resume.userState = .active
    case .forced:
      resume.userState = .active
      resume.forceStart = true
    case .paused: resume.userState = .paused
    case .stopped: resume.userState = .stopped
    }
    resume.sequential = transfer.isSequential
    resume.addedDate = transfer.added ?? Date()
    resume.completedDate = transfer.completed
    resume.uploadedTotal = transfer.uploaded
    resume.downloadedTotal = transfer.downloaded
    resume.seedingSeconds = transfer.seedingSeconds
    resume.activeSeconds = transfer.activeSeconds
    resume.downloadLimit = transfer.downloadLimit
    resume.uploadLimit = transfer.uploadLimit
    resume.trackers = transfer.trackers
    resume.priority = transfer.priority == .normal ? nil : transfer.priority.rawValue
    resume.ratioLimit =
      switch transfer.ratioLimit {
      case .general: config.defaultRatioLimit
      case .unlimited: nil
      case .value(let ratio): ratio.isFinite ? ratio : config.defaultRatioLimit
      }
    resume.seedTimeLimitMinutes =
      switch transfer.seedTimeLimit {
      case .general: config.defaultSeedTimeLimitMinutes
      case .unlimited: nil
      case .value(let minutes): minutes.isFinite ? Int(max(0, min(minutes, 1e9))) : config.defaultSeedTimeLimitMinutes
      }
    var labels = transfer.labels
    var category: String?
    if let named = transfer.category {
      if let id = options.categories[named], config.categories.category(id) != nil {
        category = id
      } else if let found = config.categories.category(named: named) {
        category = found.id
      } else if options.categoriesBecomeLabels {
        labels.insert(named, at: 0)
      }
    }
    resume.labels = ImportFiles.labels(labels)
    let isFinished = transfer.have?.isComplete == true
    if category != nil || !isFinished && transfer.finishedFolder != nil {
      var state = TransferCategoryState()
      state.id = category
      // Its files are where the other app put them, so the category doesn't move them.
      state.placeIsChosen = true
      if !isFinished, let final = transfer.finishedFolder { state.finalFolder = place(final) }
      resume.category = state
    }
    resume.cleanlyStopped = true
    return Arrival(id: transfer.id, metainfo: transfer.metainfo, rawInfo: nil, resume: resume, keepsState: options.keepsStates)
  }

  /// Whether something is where a transfer's folder or file would be, a file also in a folder of its own or under its
  /// unfinished name.
  nonisolated static func hasContent(_ arrival: Arrival) -> Bool {
    let resume = arrival.resume
    let base = URL(filePath: resume.savePath, directoryHint: .isDirectory)
    var names = [resume.folder ?? resume.name]
    if resume.folder == nil, let path = resume.renames[0], path.count > 1 { names.append(path.joined(separator: "/")) }
    if let ending = resume.partEnding { names += names.map { $0 + ending } }
    return names.contains { FileManager.default.fileExists(atPath: base.appending(path: $0).path) }
  }
}
