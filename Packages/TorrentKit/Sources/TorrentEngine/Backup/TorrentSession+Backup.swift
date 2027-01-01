import Foundation

/// A part of a backup that belongs to the app: its settings, feeds or secrets. The engine keeps it as it is.
public struct BackupSection: Sendable, Hashable {
  /// With a version in it, such as "settings.1". Secrets have names that start with "secrets.".
  public var name: String
  public var data: Data

  public init(name: String, data: Data) {
    self.name = name
    self.data = data
  }

  /// Only a backup with a password takes it.
  public var isSecret: Bool { name.hasPrefix("secrets.") }
}

/// How far a long task with backups, imports or repairs got.
public struct BackupProgress: Sendable, Hashable {
  public enum Stage: String, Sendable, Codable {
    /// Working out the key of a password, or looking at what there is.
    case preparing
    case writing
    case reading
    /// Looking whether transfers' files are where they're said to be.
    case checking
    case adding
    case exporting
    case repairing
  }

  public var stage: Stage
  public var done: Int
  public var total: Int
  /// What it's on, such as a transfer's name.
  public var item: String?

  public init(stage: Stage, done: Int = 0, total: Int = 0, item: String? = nil) {
    self.stage = stage
    self.done = done
    self.total = total
    self.item = item
  }
}

/// What was written.
public struct BackupSummary: Sendable, Hashable {
  public var url: URL
  public var transfers: Int
  public var sections: [String]
  public var isEncrypted: Bool
  public var bytes: Int64
}

/// One transfer in a backup, for showing what's in it before it's restored.
public struct BackupTransferSummary: Sendable, Hashable, Identifiable {
  public var id: TorrentID
  public var name: String
  /// Of every file, or 0 for a link whose files aren't known.
  public var size: Int64
  /// Of the pieces, 0…1, as it was when the backup was made.
  public var progress: Double
  /// The folder its files were in, on the device that made the backup.
  public var savePath: String
  /// The cloud place its files went to instead ("account/path").
  public var destination: String?
  public var category: String?
  public var labels: [String]
}

/// A backup that was read and checked from its start to its end, ready to be restored.
public struct BackupInspection: Sendable {
  public let about: BackupAbout
  public let transfers: [BackupTransferSummary]
  /// The app's parts, secrets too when it has a password.
  public let sections: [BackupSection]
  /// Every folder that its transfers name, as the device that made it wrote them.
  public let folders: [String]
  /// The cloud connections its transfers go to, by their IDs.
  public let accounts: [String]
  /// The usual download folder of the device that made it.
  public let downloadFolder: String?
  let reader: BackupReader
  let values: [String: Data]

  public func section(_ name: String) -> Data? { sections.first { $0.name == name }?.data }
}

/// How sure Swirl makes itself that files from a backup or another app are what they're said to be.
public enum ImportCheck: String, Sendable, Codable, CaseIterable {
  /// The files are there and as long as they should be, and a few pieces are read and checked. Anything that doesn't fit
  /// gets the full check.
  case quick
  /// Every piece is read and checked, which takes as long as reading all of it.
  case full
}

/// How a backup's transfers come back.
public struct RestoreOptions: Sendable, Hashable {
  /// Where the backup's folders are on this device.
  public var folders: [FolderMapping] = []
  /// For transfers whose folder isn't on this device and isn't mapped. Nil keeps the folder as it was.
  public var fallbackFolder: String?
  /// The backup's cloud connections by their IDs, and which ones they are here. "" saves on this device instead, in the
  /// fallback folder or the usual one. Connections that aren't named stay as they were, and wait until they're there.
  public var accounts: [String: String] = [:]
  /// Only these, or all of them.
  public var only: Set<TorrentID>?
  /// A transfer that's here already takes the backup's state, and otherwise it stays as it is.
  public var replacesExisting = false
  public var check: ImportCheck = .quick

  public init() {}
}

/// What a restore, an import or a repair did.
public struct RestoreReport: Sendable, Hashable {
  public var added = 0
  /// Ones that were there already and took the backup's state.
  public var replaced = 0
  public var alreadyHere = 0
  /// Ones whose files are being checked in full.
  public var checking = 0
  /// Ones whose files weren't found, which start again once they're resumed.
  public var withoutFiles = 0
  /// What went wrong, transfer by transfer, in words.
  public var problems: [String] = []
  /// The IDs of what came in.
  public var ids: [TorrentID] = []

  public init() {}

  mutating func note(_ problem: String) {
    if problems.count < 500 { problems.append(problem) }
  }
}

/// What a backup says about itself, before everything else in it.
struct BackupManifest: Codable {
  var transfers: Int
  var sections: [String]
  var downloadFolder: String?
}

/// A transfer on its way into the library from a backup, another app or a torrent file, with everything decided except
/// whether its files are there.
struct Arrival: Sendable {
  var id: TorrentID
  var metainfo: Data?
  var rawInfo: Data?
  var resume: ResumeState
  /// Whether it may keep running, paused or stopped as it was. Otherwise it comes paused.
  var keepsState = true
}

extension TorrentSession {
  // MARK: Making a backup

  /// Writes every transfer, the library's totals and history, and the app's parts into one file. Only pieces that are
  /// certainly on the disk count.
  /// - Parameters:
  ///   - password: Encrypts all of it. Secret sections need one.
  ///   - sections: The app's own parts, such as its settings and feeds.
  public func makeBackup(
    at url: URL, about: BackupAbout, password: String?, cost: BackupKeyCost = .standard, sections: [BackupSection],
    progress: @escaping @Sendable (BackupProgress) -> Void = { _ in }
  ) async throws -> BackupSummary {
    let ids = order
    progress(BackupProgress(stage: .preparing, total: ids.count))
    let writer = try await Self.offActor { try BackupWriter(at: url, about: about, password: password, cost: cost) }
    do {
      let encoder = JSONEncoder()
      let manifest = BackupManifest(transfers: ids.count, sections: sections.map(\.name), downloadFolder: configuration.downloadDirectory.path)
      let first = try encoder.encode(manifest)
      try await Self.offActor {
        try writer.add(.manifest, name: "", data: first)
        for section in sections { try writer.add(.section, name: section.name, data: section.data, isSecret: section.isSecret) }
      }
      let values = await valuesForBackup()
      try await Self.offActor { for (name, data) in values { try writer.add(.value, name: name, data: data) } }
      var batch: [(BackupEntry.Kind, String, Data)] = []
      var bytes = 0
      var written = 0
      func flush(_ entries: [(BackupEntry.Kind, String, Data)]) async throws {
        try await Self.offActor { for entry in entries { try writer.add(entry.0, name: entry.1, data: entry.2) } }
      }
      for id in ids {
        if Task.isCancelled { throw BackupError.cancelled }
        guard let controller = controllers[id] else { continue }
        let state = await controller.backupState()
        var saved = state.resume, metainfo = state.metainfo
        // A tracker's login is a password, so it only goes into a backup that has a password of its own.
        if !writer.isEncrypted {
          saved.trackers = saved.trackers.map { $0.map(TrackerURL.withoutLogin) }
          if let data = metainfo, data.contains(UInt8(ascii: "@")), var parsed = try? Metainfo(data: data),
            parsed.trackerTiers.joined().contains(where: TrackerURL.hasLogin)
          {
            parsed.trackerTiers = parsed.trackerTiers.map { $0.map(TrackerURL.withoutLogin) }
            metainfo = parsed.encoded()
          }
        }
        let resume = try encoder.encode(saved)
        batch.append((.transfer, id.rawValue, resume))
        bytes += resume.count
        if let metainfo {
          batch.append((.torrent, id.rawValue, metainfo))
          bytes += metainfo.count
        }
        written += 1
        if bytes > 4 << 20 || batch.count > 256 {
          try await flush(batch)
          batch = []
          bytes = 0
          progress(BackupProgress(stage: .writing, done: written, total: ids.count, item: state.resume.name))
        }
      }
      try await flush(batch)
      try await Self.offActor { try writer.finish() }
      let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
      progress(BackupProgress(stage: .writing, done: written, total: ids.count))
      return BackupSummary(url: url, transfers: written, sections: sections.map(\.name), isEncrypted: writer.isEncrypted, bytes: size)
    } catch {
      writer.discard()
      throw Self.backupError(error)
    }
  }

  /// The library's own parts: the totals of everything moved, and the history of it by day.
  func valuesForBackup() async -> [(String, Data)] {
    var values: [(String, Data)] = []
    if let totals = try? JSONEncoder().encode([statistics.allTimeDownloaded, statistics.allTimeUploaded]) { values.append(("stats", totals)) }
    let entries = await history(since: nil)
    if !entries.isEmpty, let data = try? JSONEncoder().encode(entries) { values.append(("history", data)) }
    return values
  }

  static func offActor<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await Task.detached(priority: .utility) { try work() }.value
  }

  static func backupError(_ error: any Error) -> any Error {
    if error is CancellationError { return BackupError.cancelled }
    return error
  }

  // MARK: Reading a backup

  /// Reads a backup from its start to its end, checking every part, and says what's in it. Nothing is changed.
  public static func inspectBackup(_ reader: BackupReader, progress: @escaping @Sendable (BackupProgress) -> Void = { _ in }) async throws
    -> BackupInspection
  {
    try await Task.detached(priority: .userInitiated) {
      var manifest: BackupManifest?
      var sections: [BackupSection] = []
      var values: [String: Data] = [:]
      var transfers: [BackupTransferSummary] = []
      var folders: [String] = []
      var seenFolders = Set<String>()
      var accounts: [String] = []
      var pending: (id: String, resume: ResumeState?, size: Int64)?
      var read = 0
      var kept = 0
      let decoder = JSONDecoder()
      func note(_ folder: String?) {
        guard let folder, !folder.isEmpty, seenFolders.insert(folder).inserted else { return }
        folders.append(folder)
      }
      func flush() {
        guard let done = pending else { return }
        pending = nil
        guard let resume = done.resume else { return }
        let have = resume.have.map { Double($0.reduce(0) { $0 + $1.nonzeroBitCount }) } ?? 0
        let count = Double(max(resume.pieceCount ?? 0, 1))
        transfers.append(
          BackupTransferSummary(
            id: TorrentID(rawValue: done.id), name: resume.name, size: done.size, progress: min(have / count, 1), savePath: resume.savePath,
            destination: resume.destination, category: resume.category?.id, labels: resume.labels))
        if resume.destination == nil {
          note(resume.savePath)
          note(resume.category?.finalFolder)
        } else if let account = resume.destination?.split(separator: "/", maxSplits: 1).first.map(String.init), !accounts.contains(account) {
          accounts.append(account)
        }
        read += 1
        if read.isMultiple(of: 100) { progress(BackupProgress(stage: .reading, done: read, total: manifest?.transfers ?? 0, item: resume.name)) }
      }
      try reader.forEach { entry in
        switch entry.kind {
        case .manifest: manifest = try? decoder.decode(BackupManifest.self, from: entry.data)
        case .section:
          // A later part of the same name takes the place of an earlier one.
          sections.removeAll { $0.name == entry.name }
          sections.append(BackupSection(name: entry.name, data: entry.data))
          kept += entry.data.count
        case .value:
          values[entry.name] = entry.data
          kept += entry.data.count
        case .transfer:
          flush()
          pending = (entry.name, try? decoder.decode(ResumeState.self, from: entry.data), 0)
        case .torrent:
          if pending?.id == entry.name, let info = try? Metainfo(data: entry.data).info { pending?.size = info.totalSize }
        case .info:
          if pending?.id == entry.name, let info = try? TorrentInfo.parse(rawInfo: entry.data) { pending?.size = info.totalSize }
        case .end, nil: break
        }
        // The app's parts and the library's own are kept until the backup is restored, so a stranger's file can't make them
        // take all the memory.
        guard kept <= 256 << 20 else { throw BackupError.tooDemanding }
      }
      flush()
      progress(BackupProgress(stage: .reading, done: read, total: read))
      return BackupInspection(
        about: reader.about, transfers: transfers, sections: sections, folders: folders, accounts: accounts,
        downloadFolder: manifest?.downloadFolder, reader: reader, values: values)
    }.value
  }

  // MARK: Restoring

  /// Puts a backup's transfers into the library, in their order after the ones that are there, with their folders and
  /// cloud places as `options` say. Files are looked at first: what's there and fits keeps its progress, what isn't comes
  /// paused and starts again when it's resumed.
  public func restoreBackup(_ inspection: BackupInspection, options: RestoreOptions, progress: @escaping @Sendable (BackupProgress) -> Void = { _ in })
    async throws -> RestoreReport
  {
    let wasEmpty = order.isEmpty && statistics.allTimeDownloaded == 0 && statistics.allTimeUploaded == 0
    let map = FolderMap(options.folders)
    let total = options.only.map { $0.count } ?? inspection.transfers.count
    var report = RestoreReport()
    let cursor = try await Self.offActor { try inspection.reader.entries() }
    let decoder = JSONDecoder()
    var pending: Arrival?
    var arrivals: [Arrival] = []
    var held = 0
    var done = 0
    func take(_ arrival: Arrival?) {
      guard var arrival else { return }
      if let only = options.only, !only.contains(arrival.id) { return }
      arrival.resume = restored(arrival.resume, map: map, options: options)
      held += (arrival.metainfo?.count ?? 0) + (arrival.rawInfo?.count ?? 0)
      arrivals.append(arrival)
    }
    while true {
      if Task.isCancelled { throw BackupError.cancelled }
      let batch = try await Self.offActor { try cursor.next() }
      if batch.isEmpty { break }
      for entry in batch {
        switch entry.kind {
        case .transfer:
          take(pending)
          pending = nil
          if let resume = try? decoder.decode(ResumeState.self, from: entry.data) {
            pending = Arrival(id: TorrentID(rawValue: entry.name), metainfo: nil, rawInfo: nil, resume: resume)
          } else {
            report.note(String(localized: "“\(entry.name)” couldn’t be read."))
          }
        case .torrent: if pending?.id.rawValue == entry.name { pending?.metainfo = entry.data }
        case .info: if pending?.id.rawValue == entry.name { pending?.rawInfo = entry.data }
        case .manifest, .section, .value, .end, nil: break
        }
      }
      // A few at a time, and fewer when their torrent files are large, so that a phone has the memory for them.
      if arrivals.count >= 64 || held > 32 << 20 {
        done += arrivals.count
        progress(BackupProgress(stage: .adding, done: done, total: total, item: arrivals.last?.resume.name))
        await takeIn(arrivals, check: options.check, replaces: options.replacesExisting, into: &report, progress: progress)
        arrivals = []
        held = 0
      }
    }
    take(pending)
    if !arrivals.isEmpty {
      done += arrivals.count
      await takeIn(arrivals, check: options.check, replaces: options.replacesExisting, into: &report, progress: progress)
    }
    progress(BackupProgress(stage: .adding, done: done, total: total))
    await restoreValues(inspection.values, wasEmpty: wasEmpty)
    return report
  }

  /// A transfer's state from a backup, at its place on this device, and as it would be after a clean stop.
  func restored(_ saved: ResumeState, map: FolderMap, options: RestoreOptions) -> ResumeState {
    var resume = saved
    let fallback = options.fallbackFolder ?? configuration.downloadDirectory.path
    func place(_ folder: String) -> String {
      if let mapped = map.map(folder) { return mapped }
      if !FolderMap.isWindowsPath(folder), FileManager.default.fileExists(atPath: folder) { return folder }
      return options.fallbackFolder ?? folder
    }
    if let destination = resume.destination {
      let parts = destination.split(separator: "/", maxSplits: 1).map(String.init)
      if let account = parts.first, let choice = options.accounts[account] {
        if choice.isEmpty {
          // Saved on this device instead, from the start.
          resume.destination = nil
          resume.stream = nil
          resume.savePath = fallback
          resume.have = nil
        } else if choice != account {
          resume.destination = parts.count > 1 ? "\(choice)/\(parts[1])" : choice
          resume.stream = nil
          resume.have = nil
        }
      }
    }
    if resume.destination == nil, saved.destination == nil { resume.savePath = place(resume.savePath) }
    if let final = resume.category?.finalFolder { resume.category?.finalFolder = place(final) }
    // What an interruption left behind on the other device isn't here.
    resume.category?.afterwards?.work = nil
    resume.cleanlyStopped = true
    resume.errorMessage = nil
    return resume
  }

  /// The totals go to a library that has none of its own yet, and the history's days that aren't here are added.
  func restoreValues(_ values: [String: Data], wasEmpty: Bool) async {
    if wasEmpty, let data = values["stats"], let totals = try? JSONDecoder().decode([Int64].self, from: data), totals.count == 2, totals.allSatisfy({ $0 >= 0 }) {
      allTimeBase = (totals[0], totals[1])
      if let saved = try? JSONEncoder().encode(totals) { try? await database.setValue(saved, for: "stats") }
    }
    if let data = values["history"], let entries = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
      let known = Set(await history(since: nil).map(\.day))
      // A backup can come from anyone: its rows are made the way the library makes its own.
      let new = entries.filter { !known.contains($0.day) && $0.day.count == 10 }.prefix(TransferHistory.maximumRows).map {
        HistoryEntry(
          day: $0.day, category: TransferHistory.cleaned($0.category, length: 100), tracker: TransferHistory.cleaned($0.tracker, length: 255),
          downloaded: max($0.downloaded, 0), uploaded: max($0.uploaded, 0), finished: max($0.finished, 0))
      }
      if !new.isEmpty { try? await database.addHistory(new) }
    }
  }

  // MARK: Taking transfers in

  /// What the files of a transfer from elsewhere turned out to be.
  enum Finding: Sendable {
    /// What it claims is there, and the pieces that were read are right. Or it claims nothing and nothing is there.
    case confirmed
    /// Something is there, but it isn't sure what. Every piece gets checked.
    case needsFullCheck
    /// It claims pieces whose files aren't there.
    case missing
  }

  /// Brings transfers into the library one after another: looks at their files, takes their places, saves them all at
  /// once, and starts the checks they need.
  func takeIn(
    _ arrivals: [Arrival], check: ImportCheck, replaces: Bool, into report: inout RestoreReport,
    progress: @escaping @Sendable (BackupProgress) -> Void = { _ in }
  ) async {
    var ready: [(arrival: Arrival, findsPlace: Bool, checks: Bool, replaced: Bool)] = []
    var claimed: [TorrentID] = []
    var previous: [StoredTorrent] = []
    for (index, original) in arrivals.enumerated() {
      var arrival = original
      let name = arrival.resume.name
      var info: TorrentInfo?
      if let data = arrival.metainfo {
        guard let metainfo = try? Metainfo(data: data) else {
          report.note(String(localized: "“\(name)” couldn’t be read."))
          continue
        }
        guard metainfo.info.infoHashes.id == arrival.id else {
          report.note(String(localized: "“\(name)” doesn’t match its torrent file, so it was left out."))
          continue
        }
        info = metainfo.info
      } else if let raw = arrival.rawInfo {
        guard let parsed = try? TorrentInfo.parse(rawInfo: raw), parsed.infoHashes.id == arrival.id else {
          report.note(String(localized: "“\(name)” doesn’t match its torrent file, so it was left out."))
          continue
        }
        info = parsed
      } else {
        guard let link = arrival.resume.magnetURI.flatMap({ try? MagnetLink($0) }), link.infoHashes.id == arrival.id else {
          report.note(String(localized: "“\(name)” has neither a torrent file nor a magnet link, so it was left out."))
          continue
        }
        // A link has nothing on the disk yet.
        arrival.resume.have = nil
        arrival.resume.pieceCount = nil
      }
      var replaced = false
      if controllers[arrival.id] != nil || ready.contains(where: { $0.arrival.id == arrival.id }) {
        guard replaces, !ready.contains(where: { $0.arrival.id == arrival.id }) else {
          report.alreadyHere += 1
          continue
        }
        // Its files stay where they are, and what it was comes back if the backup's state can't be saved.
        if let old = controllers[arrival.id] {
          let state = await old.backupState()
          var rawInfo: Data?
          if state.metainfo == nil { rawInfo = await old.info?.rawInfo }
          previous.append(StoredTorrent(id: arrival.id, metainfo: state.metainfo, rawInfo: rawInfo, resume: state.resume))
        }
        await remove([arrival.id], deleteData: false)
        replaced = true
      }
      if !arrival.keepsState { arrival.resume.userState = .paused }
      var findsPlace = false
      var checks = false
      if let info, arrival.resume.destination == nil {
        if let data = arrival.resume.have, arrival.resume.pieceCount != info.pieceCount || Bitfield(bytes: data, count: info.pieceCount) == nil {
          arrival.resume.have = nil
        }
        if let saved = arrival.resume.filePriorities, saved.count != info.files.count { arrival.resume.filePriorities = nil }
        let have = arrival.resume.have.flatMap { Bitfield(bytes: $0, count: info.pieceCount) } ?? Bitfield(count: info.pieceCount)
        let storage = DiskStorage(
          info: info, saveDirectory: URL(filePath: arrival.resume.savePath, directoryHint: .isDirectory),
          folder: TorrentController.folder(info, arrival.resume), renames: TorrentController.renames(info, arrival.resume), ending: arrival.resume.partEnding)
        if index.isMultiple(of: 8) { progress(BackupProgress(stage: .checking, done: index, total: arrivals.count, item: name)) }
        let finding = await Self.examine(storage, info: info, have: have, check: check)
        let place = await storage.contentURL
        await storage.closeAll()
        switch finding {
        case .confirmed where !have.isEmpty:
          if places.claim(place, for: arrival.id) {
            arrival.resume.needsPlace = nil
            claimed.append(arrival.id)
          } else {
            // Those files are another transfer's.
            Self.startOver(&arrival.resume)
            findsPlace = true
            report.note(String(localized: "Another transfer has the same files as “\(name)”, so it gets a name of its own."))
          }
        case .confirmed:
          arrival.resume.needsPlace = true
          findsPlace = true
        case .needsFullCheck:
          arrival.resume.have = nil
          arrival.resume.needsPlace = true
          findsPlace = true
          checks = true
        case .missing:
          Self.startOver(&arrival.resume)
          findsPlace = true
          report.withoutFiles += 1
        }
      } else if info != nil {
        arrival.resume.needsPlace = nil
      }
      arrival.resume.queuePosition = order.count + ready.count
      ready.append((arrival, findsPlace, checks, replaced))
    }
    guard !ready.isEmpty else { return }
    do {
      try await database.addAll(ready.map { (id: $0.arrival.id, metainfo: $0.arrival.metainfo, rawInfo: $0.arrival.rawInfo, resume: $0.arrival.resume) })
    } catch {
      for id in claimed { places.release(id) }
      // What was to be replaced comes back as it was.
      for stored in previous {
        guard (try? restore(stored)) != nil else { continue }
        eventContinuation.yield(.added(stored.id))
      }
      try? await database.addAll(previous.map { (id: $0.id, metainfo: $0.metainfo, rawInfo: $0.rawInfo, resume: $0.resume) })
      if !previous.isEmpty { requestQueueUpdate() }
      reportLibrary(error)
      report.note(error.localizedDescription)
      return
    }
    for item in ready {
      let id = item.arrival.id
      do {
        try restore(StoredTorrent(id: id, metainfo: item.arrival.metainfo, rawInfo: item.arrival.rawInfo, resume: item.arrival.resume))
      } catch {
        places.release(id)
        try? await database.delete(id: id)
        report.note(String(localized: "“\(item.arrival.resume.name)” couldn’t be read."))
        continue
      }
      if item.findsPlace { await controllers[id]?.findPlace() }
      if item.checks {
        report.checking += 1
      }
      if item.replaced { report.replaced += 1 } else { report.added += 1 }
      report.ids.append(id)
      eventContinuation.yield(.added(id))
    }
    requestQueueUpdate()
  }

  /// Nothing of it is on this device: it starts again from the beginning, and waits for the person to say so if it had
  /// come anywhere, so that nothing is downloaded again without asking.
  static func startOver(_ resume: inout ResumeState) {
    let hadProgress = resume.have.map { $0.contains { $0 != 0 } } ?? false
    resume.have = nil
    resume.needsPlace = true
    resume.completedDate = nil
    resume.category?.afterwards = nil
    if hadProgress, resume.userState == .active { resume.userState = .paused }
  }

  /// Looks at a transfer's files without changing anything: whether they're there and as long as they have to be, and
  /// for the quick check, whether the first, a middle and the last piece it claims are right.
  static func examine(_ storage: DiskStorage, info: TorrentInfo, have: Bitfield, check: ImportCheck) async -> Finding {
    let hasContent = await storage.hasContent
    if have.isEmpty { return hasContent ? .needsFullCheck : .confirmed }
    switch await storage.presence(of: have) {
    case .noFolder: return .missing
    case .incomplete: return hasContent ? .needsFullCheck : .missing
    case .complete:
      if check == .full { return .needsFullCheck }
      for piece in samples(of: have, info: info) {
        let isRight = await storage.verify(piece: piece, info: info)
        if !isRight { return .needsFullCheck }
      }
      return .confirmed
    }
  }

  /// The pieces a quick check reads: the first, one in the middle and the last of those it has, as long as they don't
  /// take more than 48 MB to read. Always the same ones, so a check gives the same answer twice.
  static func samples(of have: Bitfield, info: TorrentInfo) -> [Int] {
    let all = have.setIndices
    guard let first = all.first, let last = all.last else { return [] }
    var chosen = [first]
    let middle = all[all.count / 2]
    if !chosen.contains(middle) { chosen.append(middle) }
    if !chosen.contains(last) { chosen.append(last) }
    var budget = 48 << 20
    return chosen.filter { piece in
      let size = info.pieceSize(piece)
      defer { budget -= size }
      return piece == first || budget >= size
    }
  }

  // MARK: Automatic copies

  /// Changes as soon as anything that a backup keeps changes, apart from how far transfers got, so that an automatic copy
  /// is only made when there's something new to keep.
  public func libraryFingerprint() async -> String {
    var hasher = BackupFingerprint()
    for id in order {
      guard let controller = controllers[id] else { continue }
      let snapshot = await controller.snapshot()
      hasher.add(id.rawValue, snapshot.name, snapshot.savePath, snapshot.destination ?? "", snapshot.category ?? "", snapshot.labels.joined(separator: ","))
      hasher.add(String(snapshot.isComplete), String(snapshot.priority.rawValue), snapshot.downloadLimit.map(String.init) ?? "", snapshot.uploadLimit.map(String.init) ?? "")
      hasher.add(snapshot.ratioLimit.map { String($0) } ?? "", snapshot.activity == .paused || snapshot.activity == .stopped ? "rest" : "run")
    }
    return hasher.value
  }
}

/// A SHA-256 hash over many small texts, each with its length, so that no two lists of them hash the same.
struct BackupFingerprint {
  private var data = Data()

  mutating func add(_ texts: String...) {
    for text in texts {
      let bytes = Data(text.utf8)
      data.append(BackupFormat.uint32(bytes.count))
      data.append(bytes)
    }
  }

  var value: String { Hashing.sha256(data).hexString }
}

extension TorrentController {
  /// How it would be saved now, for a backup. Only pieces that are certainly on the disk count.
  func backupState() async -> (resume: ResumeState, metainfo: Data?) {
    var state = resume
    if let picker, let info {
      var have = picker.have
      if let safe = safeHave.flatMap({ Bitfield(bytes: $0, count: info.pieceCount) }) {
        for piece in have.setIndices where !safe[piece] { have[piece] = false }
      }
      state.have = have.bytes
      state.pieceCount = info.pieceCount
      state.filePriorities = filePriorities.map(\.rawValue)
    }
    state.peers = Array(peers.values.compactMap(\.connectableAddress).prefix(50))
    state.magnetURI = currentMagnet
    state.errorMessage = errorMessage
    state = await Self.adding(stream, to: state)
    return (state, metainfoData)
  }
}
