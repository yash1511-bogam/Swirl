import Foundation

/// A transfer's category: what it was put into when it was added, what the rules say once a link's files are known,
/// what happens once it's finished, and moving its files.
extension TorrentController {
  var categorySettings: CategorySettings { environment.configuration().categories }

  /// Its category's rules for the queue. The queue reads them here, with nil for the general settings.
  var categoryQueueRules: CategoryQueueRules? { categorySettings.category(resume.category?.id)?.queue }

  var categoryID: String? { resume.category?.id }

  var displayName: String { resume.name }

  /// Where its files go once they're finished, when that's another folder than the one they download into.
  var finalFolder: String? { resume.category?.finalFolder }

  /// What rules can know about it now.
  var categoryFacts: TransferFacts {
    let trackers = resume.trackers.flatMap { $0 }, source = resume.category?.source ?? .person
    if let info { return TransferFacts(info: info, trackers: trackers, source: source) }
    return TransferFacts(name: resume.name, trackerHosts: trackers, source: source)
  }

  // MARK: Metadata

  /// A link's files are known now, before anything is saved: the rules that waited for them decide, and the files that
  /// are left out are left out. Called by `installMetadata`.
  func categoryMetadataArrived(_ info: TorrentInfo) {
    let settings = categorySettings
    var state = resume.category ?? TransferCategoryState()
    if state.isUndecided == true {
      state.isUndecided = nil
      resume.category = state
      let facts = TransferFacts(info: info, trackers: resume.trackers.flatMap { $0 }, source: state.source ?? .person)
      if case .category(let id) = settings.decide(facts), let category = settings.category(id) {
        // Nothing was saved yet, so it can still go to the cloud instead, or come from there.
        TorrentSession.sort(&resume, into: category, configuration: environment.configuration(), isAdding: false, movesToCloud: true)
        torrentDownload.setRate(resume.downloadLimit)
        torrentUpload.setRate(resume.uploadLimit)
        log(.info, String(localized: "Put into the category “\(category.name)”"))
      }
    }
    // A link that names its files chose them already.
    guard selectedFiles == nil, resume.category?.keepsFiles != true, resume.filePriorities == nil else { return }
    if let priorities = Self.skipping(info, settings.skipRules(for: resume.category?.id)) {
      resume.filePriorities = priorities
      log(.info, String(localized: "Left out the files the settings say to skip"))
    }
  }

  /// Priorities that leave out what the rules say, or nil if nothing is left out.
  static func skipping(_ info: TorrentInfo, _ rules: FileSkipRules) -> [Int]? {
    let files = info.files.filter { !$0.isPadding }.map { FileSkipRules.File(index: $0.index, path: $0.path, size: $0.length) }
    let skipped = rules.skipped(files)
    guard !skipped.isEmpty else { return nil }
    return info.files.indices.map { skipped.contains($0) ? FilePriority.skip.rawValue : FilePriority.normal.rawValue }
  }

  // MARK: Finished

  /// What its category says happens now that it's finished. Called once, when it first finishes.
  func planAfterwards() {
    guard resume.category?.afterwards == nil else { return }
    let category = categorySettings.category(resume.category?.id)
    var steps: [AfterwardsStep] = []
    if resume.destination == nil {
      // A new name goes with the folder for finished files, so the files move only once.
      if let naming = category?.naming?.trimmingCharacters(in: .whitespaces), !naming.isEmpty {
        steps.append(.rename(naming))
      } else if let final = resume.category?.finalFolder, URL(filePath: final).standardizedFileURL != URL(filePath: resume.savePath).standardizedFileURL {
        steps.append(.move(final))
      }
      if let unpack = category?.afterwards.unpack { steps.append(.unpack(unpack)) }
      if let cloud = category?.afterwards.copyToCloud, !cloud.isEmpty { steps.append(.copyToCloud(cloud)) }
    }
    if category?.afterwards.notifies == true { steps.append(.notify) }
    if let automation = category?.afterwards.automation?.trimmingCharacters(in: .whitespaces), !automation.isEmpty {
      steps.append(.automation(automation))
    }
    guard !steps.isEmpty else { return }
    var state = resume.category ?? TransferCategoryState()
    state.afterwards = AfterwardsState(steps: steps)
    resume.category = state
    resumeDirty = true
    saveResume()
  }

  var afterwards: AfterwardsState? { resume.category?.afterwards }

  /// Forgets what went wrong after it finished, once everything else is done.
  func dismissAfterwards() {
    guard let state = resume.category?.afterwards, state.isComplete else { return }
    resume.category?.afterwards?.problems = []
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }

  func setAfterwards(_ state: AfterwardsState) async {
    var category = resume.category ?? TransferCategoryState()
    category.afterwards = state
    resume.category = category
    resumeDirty = true
    await saveResume().value
    environment.stateChanged()
  }

  /// For the snapshot, while something is to be done or went wrong.
  var afterwardsStatus: AfterwardsStatus? {
    guard let state = resume.category?.afterwards, !state.isComplete || !state.problems.isEmpty else { return nil }
    let step = state.isComplete ? nil : state.steps[state.next]
    return AfterwardsStatus(
      step: step?.kind, done: state.next, total: state.steps.count, progress: nil, isWaiting: step?.isTheApps == true, problems: state.problems,
      results: state.done)
  }

  /// Whether it reached its seeding goal, and what its category says should happen then. A transfer to the cloud can't
  /// seed, so for it the goal is reached once it's finished.
  var goalAction: GoalAction? {
    guard let category = categorySettings.category(resume.category?.id), category.whenGoalReached != .stop, isFinished, !resume.forceStart else {
      return nil
    }
    if let state = resume.category?.afterwards, !state.isComplete { return nil }
    // One that seeds from the cloud has goals like any other.
    if resume.destination != nil, !seedsFromCloud { return category.whenGoalReached }
    if let limit = resume.ratioLimit, ratio >= limit { return category.whenGoalReached }
    if let limit = resume.seedTimeLimitMinutes, seedingMinutes >= limit { return category.whenGoalReached }
    return nil
  }

  /// Where its files are now, and what each is called, for unpacking.
  func finishedFiles() async -> [(index: Int, url: URL)] {
    guard resume.destination == nil, let info, let storage = storage as? DiskStorage else { return [] }
    var files: [(index: Int, url: URL)] = []
    for file in info.files where !file.isPadding && filePriorities[file.index] != .skip {
      files.append((file.index, await storage.fileURL(file.index)))
    }
    return files
  }

  var contentPlace: URL? {
    get async {
      guard resume.destination == nil else { return nil }
      if let storage = storage as? DiskStorage { return await storage.contentURL }
      return nil
    }
  }

  var trackerHosts: [String] { resume.trackers.flatMap { $0 }.compactMap { URL(string: $0)?.host } }

  /// What its name would be after a pattern.
  func patternName(_ pattern: String, category: String?) -> (folders: [String], name: String)? {
    let values = NamePattern.Values(
      name: resume.name, category: category, trackerHosts: trackerHosts, finished: resume.completedDate ?? Date(), added: resume.addedDate,
      isFile: info?.isMultiFile == false)
    return NamePattern(pattern).render(values)
  }

  // MARK: Changes from many at once

  var currentValues: TransferValues {
    TransferValues(
      category: resume.category?.id, labels: resume.labels, priority: priority.rawValue, downloadLimit: resume.downloadLimit,
      uploadLimit: resume.uploadLimit, ratioLimit: resume.ratioLimit, seedTimeLimitMinutes: resume.seedTimeLimitMinutes, sequential: resume.sequential,
      folder: resume.savePath, isLocal: resume.destination == nil)
  }

  /// Everything of a change but moving files, which the session does. Returns where its category wants its files, if
  /// that's another folder on this device.
  func apply(_ change: TransferChange) -> URL? {
    var folder: URL?
    switch change.category {
    case .noCategory?:
      var state = resume.category ?? TransferCategoryState()
      state.id = nil
      state.isUndecided = nil
      state.finalFolder = nil
      resume.category = state
    case .category(let id, let appliesSettings)?:
      let settings = categorySettings
      if appliesSettings, let category = settings.category(id) {
        let before = resume.savePath
        let finished = isFinished
        TorrentSession.sort(&resume, into: category, configuration: environment.configuration(), isAdding: false, isFinished: finished, movesToCloud: false)
        // The session moves the files there. Until then, the transfer stays where its files are.
        if resume.destination == nil, resume.savePath != before {
          folder = URL(filePath: resume.savePath, directoryHint: .isDirectory)
          resume.savePath = before
        }
        torrentDownload.setRate(resume.downloadLimit)
        torrentUpload.setRate(resume.uploadLimit)
      } else {
        var state = resume.category ?? TransferCategoryState()
        state.id = settings.category(id) == nil ? nil : id
        state.isUndecided = nil
        resume.category = state
      }
    case nil: break
    }
    if let labels = change.labels { resume.labels = Self.cleaned(labels) }
    for label in Self.cleaned(change.addLabels) where !resume.labels.contains(label) { resume.labels.append(label) }
    if !change.removeLabels.isEmpty { resume.labels.removeAll { change.removeLabels.contains($0) } }
    if let priority = change.priority { resume.priority = priority == .normal ? nil : priority.rawValue }
    if let limits = change.limits { setLimits(download: limits.download, upload: limits.upload) }
    if let goals = change.seeding { setSeedingGoals(ratio: goals.ratio, minutes: goals.minutes) }
    if let sequential = change.sequential { setSequential(sequential) }
    resumeDirty = true
    saveResume()
    environment.stateChanged()
    if let path = change.folder { return URL(filePath: path, directoryHint: .isDirectory) }
    return folder
  }

  static func cleaned(_ labels: [String]) -> [String] {
    var result: [String] = []
    for label in labels.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !label.isEmpty && !result.contains(label) {
      result.append(String(label.prefix(100)))
    }
    return Array(result.prefix(50))
  }

  // MARK: Moving files

  /// Stops the transfer and works out what moving its files to `directory`, maybe as `name`, means. The new place is
  /// reserved, so no other transfer takes it meanwhile. Nil if it goes to the cloud, which isn't moved.
  func beginRelocation(to directory: URL, name: String?) async -> (relocation: Relocation, wasRunning: Bool)? {
    guard resume.destination == nil, await placeDecided() else { return nil }
    let wasRunning = isRunning
    if wasRunning { await stop(announce: false)?.save.value }
    var current = URL(filePath: resume.savePath, directoryHint: .isDirectory).appending(path: PathSanitizer.component(resume.name) ?? "Transfer")
    if let storage = storage as? DiskStorage {
      current = await storage.contentURL
      await storage.closeAll()
    }
    // Without any of its files on the disk yet, what has its name at the new place may be its own, moved there by hand: only
    // other transfers' places are taken then, and its check decides once it's there (endRelocation).
    let hasFiles = Relocation.exists(current)
    let oldName = current.lastPathComponent
    let isFile = info?.isMultiFile == false
    var wanted = oldName
    if let given = name.flatMap(PathSanitizer.component) {
      wanted = given
      // A file that isn't complete keeps its ending on disk under the new name too, so that its storage still finds it.
      if isFile, let disk = storage as? DiskStorage { wanted = await disk.diskName(0, given) }
    }
    var taken = Set<String>()
    var chosen = wanted
    for _ in 0..<50 {
      guard
        let free = NamePattern.freeName(wanted, isFile: isFile, isTaken: { candidate in
          let url = directory.appending(path: candidate)
          // Its own place isn't taken by itself, also with other capital letters where the disk doesn't tell them apart. Where it
          // does, as on Android and Linux, "film" next to "Film" is another file.
          if url.standardizedFileURL.path == current.standardizedFileURL.path || Relocation.isSameItem(url, current) { return taken.contains(candidate) }
          return taken.contains(candidate) || (hasFiles && Relocation.exists(url))
        })
      else { break }
      chosen = free
      if environment.places.claim(directory.appending(path: free), for: id) { break }
      taken.insert(free)
    }
    var relocation = Relocation(id: id, from: current.deletingLastPathComponent(), name: oldName, to: directory, newName: chosen)
    if !hasFiles { relocation.hadNothing = true }
    return (relocation, wasRunning)
  }

  /// After the files were moved, or weren't: the transfer takes its new place, or keeps its old one, and goes on.
  func endRelocation(_ relocation: Relocation, moved: Bool, wasRunning: Bool) async {
    if moved {
      let directory = URL(filePath: relocation.to, directoryHint: .isDirectory)
      if let storage = storage as? DiskStorage {
        await storage.adopt(directory, name: relocation.newName)
        resume.folder = await storage.folder
        resume.renames = await storage.renames
      }
      if relocation.newName != relocation.name {
        // Without the ending that an unfinished file has on disk.
        resume.name = await (storage as? DiskStorage)?.placeURL.lastPathComponent ?? relocation.newName
        log(.info, String(localized: "Renamed to “\(resume.name)”"))
      }
      resume.savePath = directory.path
      // What has its name there wasn't moved by Swirl, so its check finds out whose it is (findPlace).
      if relocation.hadNothing == true { resume.needsPlace = true }
    }
    await keepPlace()
    resumeDirty = true
    await saveResume().value
    // Not if the person paused or stopped it while its files moved.
    if wasRunning, resume.userState == .active { start() }
    environment.stateChanged()
  }

  /// What a move that an interruption stopped did, now that it's finished or undone.
  func recoverRelocation(_ relocation: Relocation) async {
    // A rename in the same folder leaves the folder as it was, so the name also has to say so: the one kept is without the
    // ending that an unfinished file has on disk.
    let ending = resume.partEnding ?? ""
    let newName = !ending.isEmpty && relocation.newName.hasSuffix(ending) ? String(relocation.newName.dropLast(ending.count)) : relocation.newName
    let isRecorded = URL(filePath: resume.savePath).standardizedFileURL == URL(filePath: relocation.to).standardizedFileURL
      && (relocation.newName == relocation.name || resume.name == newName)
    let outcome = await Task.detached { relocation.recover(isRecorded: isRecorded) }.value
    guard outcome == .moved, !isRecorded else { return }
    await endRelocation(relocation, moved: true, wasRunning: false)
  }
}
