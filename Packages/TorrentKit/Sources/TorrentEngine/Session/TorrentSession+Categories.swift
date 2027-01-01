import Foundation

/// Categories in the session: sorting what's added, what happens once a transfer is finished, moving files with a
/// journal, and changing many transfers at once with progress and undo.
extension TorrentSession {
  /// Progress of batches, and what the app is asked to do after a transfer finished. One reader at a time.
  public nonisolated var categoryEvents: AsyncStream<CategoryEvent> { categoryWork.events }

  static let relocationsKey = "categoryRelocations"

  // MARK: Adding

  /// Puts a transfer that's being added into its category, before its controller exists. Called by `add`.
  /// - Parameter info: Nil for a link, whose files aren't known yet. Rules that ask about them decide once they are.
  func sortIntoCategory(_ resume: inout ResumeState, options: AddTorrentOptions, info: TorrentInfo?, trackers: [String]) {
    let configuration = self.configuration
    let settings = configuration.categories
    var state = TransferCategoryState()
    if options.source != .person { state.source = options.source }
    if options.placeIsChosen { state.placeIsChosen = true }
    if !options.filePriorities.isEmpty { state.keepsFiles = true }
    resume.category = state
    var chosen: TransferCategory?
    switch options.category {
    case .noCategory: break
    case .category(let id): chosen = settings.category(id)
    case .automatic:
      let facts = info.map { TransferFacts(info: $0, trackers: trackers, source: options.source) }
        ?? TransferFacts(name: resume.name, trackerHosts: trackers, source: options.source)
      switch settings.decide(facts) {
      case .category(let id): chosen = settings.category(id)
      case .noCategory: break
      case .undecided: resume.category?.isUndecided = true
      }
    }
    if let chosen {
      Self.sort(&resume, into: chosen, configuration: configuration, isAdding: true, movesToCloud: true)
    } else {
      Self.useUnfinishedFolder(&resume, configuration: configuration)
    }
    if let info, state.keepsFiles != true, let priorities = TorrentController.skipping(info, settings.skipRules(for: resume.category?.id)) {
      resume.filePriorities = priorities
    }
    // A torrent file may have to make room for itself, but not on the way to the cloud.
    if info != nil { resume.needsPlace = resume.destination == nil ? true : nil }
    if resume.category?.isEmpty == true, resume.category?.source == nil, resume.category?.placeIsChosen == nil, resume.category?.keepsFiles == nil {
      resume.category = nil
    }
  }

  /// Puts a transfer into a category: its place, limits, seeding goals, priority and how it's added.
  /// - Parameters:
  ///   - isAdding: Whether it's being added, when the category can also say that it starts paused.
  ///   - isFinished: Its files then go to where finished ones go, rather than to the folder for unfinished ones.
  ///   - movesToCloud: Nothing of it is saved yet, so it can go to the cloud instead of this device, or come from there.
  static func sort(
    _ resume: inout ResumeState, into category: TransferCategory, configuration: SessionConfiguration, isAdding: Bool, isFinished: Bool = false,
    movesToCloud: Bool
  ) {
    var state = resume.category ?? TransferCategoryState()
    state.id = category.id
    state.isUndecided = nil
    let keepsPlace = state.placeIsChosen == true
    if case .cloud(let text)? = category.place {
      if !keepsPlace, movesToCloud {
        resume.destination = text
        state.finalFolder = nil
      }
    } else {
      let hasFolder = category.place != nil || category.unfinishedFolder != nil
      if resume.destination != nil, !keepsPlace, movesToCloud, hasFolder { resume.destination = nil }
      if resume.destination == nil, hasFolder {
        // Where it's finished, also when it's in a folder for unfinished files now.
        let current = state.finalFolder ?? resume.savePath
        let final = keepsPlace ? current : (category.place?.folder ?? current)
        // Without a folder of its own for unfinished files, the general one counts (TorrentSession+Disk.swift).
        if let unfinished = unfinishedFolder(category.unfinishedFolder, name: resume.name, final: final, configuration: configuration), !isFinished,
          unfinished != final
        {
          resume.savePath = unfinished
          state.finalFolder = final
        } else {
          resume.savePath = final
          state.finalFolder = nil
        }
      }
    }
    if let limit = category.downloadLimit { resume.downloadLimit = limit > 0 ? limit : nil }
    if let limit = category.uploadLimit { resume.uploadLimit = limit > 0 ? limit : nil }
    if let goals = category.seeding {
      resume.ratioLimit = goals.ratio
      resume.seedTimeLimitMinutes = goals.minutes
    }
    if let priority = category.priority { resume.priority = priority == .normal ? nil : priority.rawValue }
    if let sequential = category.sequential { resume.sequential = sequential }
    if isAdding, category.startsPaused == true { resume.userState = .paused }
    resume.category = state
  }

  // MARK: Starting

  /// Before any transfer runs: moves of files that the app was closed in the middle of are finished or forgotten, and
  /// batches go on where they were. Called by `start`.
  func startCategories() async {
    if let data = try? await database.value(for: Self.relocationsKey), let saved = try? JSONDecoder().decode([String: Relocation].self, from: data),
      !saved.isEmpty
    {
      for (key, relocation) in saved { await controllers[TorrentID(rawValue: key)]?.recoverRelocation(relocation) }
      try? await saveRelocations()
    }
    if let data = try? await database.value(for: BatchJournal.key), let journal = try? JSONDecoder().decode(BatchJournal.self, from: data) {
      categoryWork.state.withLock { $0.journal = journal }
    }
    runBatches()
  }

  /// Called with every refresh: unpacking's progress goes into the snapshots, what's next after finishing starts, and
  /// transfers whose category removes them at their seeding goal are removed.
  func categoryTick(_ snapshots: inout [TorrentSnapshot]) async {
    let settings = configuration.categories
    let (progress, busy, requested) = categoryWork.state.withLock { ($0.progress, $0.busy, $0.requested) }
    var due: [TorrentID] = []
    var goals: [TorrentID] = []
    for index in snapshots.indices {
      let snapshot = snapshots[index]
      if let value = progress[snapshot.id] { snapshots[index].afterwards?.progress = value }
      // What the engine does goes on; what the app does is asked for once.
      if let afterwards = snapshot.afterwards, let step = afterwards.step, !busy.contains(snapshot.id),
        step == .rename || step == .move || step == .unpack || !requested.contains("\(snapshot.id.rawValue)#\(afterwards.done)")
      {
        due.append(snapshot.id)
      }
      if snapshot.isComplete, snapshot.afterwards?.step == nil, let category = settings.category(snapshot.category), category.whenGoalReached != .stop {
        goals.append(snapshot.id)
      }
    }
    for id in due { Task { await self.runAfterwards(id) } }
    for id in goals where !categoryWork.isBusy(id) {
      guard let controller = controllers[id], let action = await controller.goalAction else { continue }
      Task { await self.remove([id], deleteData: action == .removeWithFiles) }
    }
  }

  // MARK: Moving files

  /// Moves a transfer's files, noted in the library before anything moves, so that an interruption is finished or
  /// undone at the next start. On the same disk it's instant; between disks the files are copied first.
  /// - Parameter name: Another name for them, if that's free there, and otherwise one with a number.
  func relocate(_ id: TorrentID, to directory: URL, name: String? = nil) async throws {
    guard let controller = controllers[id] else { throw SessionError.notFound }
    guard let begun = await controller.beginRelocation(to: directory, name: name) else { return }
    let relocation = begun.relocation
    guard relocation.isNeeded else { return await controller.endRelocation(relocation, moved: false, wasRunning: begun.wasRunning) }
    // A copy to another drive can take long, and it's work until the files are in place (TransferWork.swift).
    let busy = beginWork(.move)
    defer { endWork(busy) }
    categoryWork.state.withLock { $0.relocations[relocation.id] = relocation }
    do {
      try await saveRelocations()
    } catch {
      // Without a note in the library, nothing is moved.
      categoryWork.state.withLock { $0.relocations[relocation.id] = nil }
      await controller.endRelocation(relocation, moved: false, wasRunning: begun.wasRunning)
      throw error
    }
    CrashPoints.reach(.moveNoted, at: relocation.from)
    // On the queue for moves, so that copying to another drive takes no thread from the others (DiskScheduler.swift).
    let result = await DiskScheduler.shared.moving { Result { try relocation.perform() } }
    let moved: Bool
    if case .success = result { moved = true } else { moved = false }
    // Not once the session shuts down: it starts with the next start then.
    let restarts = begun.wasRunning && !categoryWork.state.withLock({ $0.isStopping })
    await controller.endRelocation(relocation, moved: moved, wasRunning: restarts)
    if moved { CrashPoints.reach(.moveRecorded, at: relocation.to) }
    // What's left of the original between disks is removed at the next start.
    let isLeft = moved && relocation.source.path.lowercased() != relocation.target.path.lowercased() && Relocation.exists(relocation.source)
    if !isLeft {
      categoryWork.state.withLock { $0.relocations[relocation.id] = nil }
      try? await saveRelocations()
    }
    try result.get()
  }

  func saveRelocations() async throws {
    let all = categoryWork.state.withLock { $0.relocations }
    let data = try JSONEncoder().encode(all)
    try await database.setValue(data, for: Self.relocationsKey)
  }

  // MARK: After finishing

  /// Does what's next for a transfer that finished: renaming, moving and unpacking here, one step after another, and
  /// asks the app for the rest. Every step is noted once it's done.
  func runAfterwards(_ id: TorrentID) async {
    guard let controller = controllers[id], categoryWork.claim(id) else { return }
    defer { categoryWork.release(id) }
    guard var state = await controller.afterwards else { return }
    while !state.isComplete, controllers[id] != nil {
      let step = state.steps[state.next]
      if step.isTheApps {
        let key = "\(id.rawValue)#\(state.next)"
        let isNew = categoryWork.state.withLock { $0.requested.insert(key).inserted }
        if isNew, let request = await afterwardsRequest(id, controller, state) { categoryWork.continuation.yield(.afterwards(request)) }
        return
      }
      switch step {
      case .rename(let pattern): await renameAfterwards(id, controller, pattern, &state)
      case .move(let folder):
        do {
          try await relocate(id, to: URL(filePath: folder, directoryHint: .isDirectory))
          let name = URL(filePath: folder).lastPathComponent
          state.note(done: String(localized: "Moved to “\(name)”"))
        } catch {
          state.note(problem: error.localizedDescription)
        }
      case .unpack(let place): await unpackAfterwards(id, controller, place, &state)
      case .copyToCloud, .notify, .automation: break
      }
      state.next += 1
      state.isHandedOver = nil
      await controller.setAfterwards(state)
    }
  }

  private func renameAfterwards(_ id: TorrentID, _ controller: TorrentController, _ pattern: String, _ state: inout AfterwardsState) async {
    let category = configuration.categories.category(await controller.categoryID)?.name
    guard let rendered = await controller.patternName(pattern, category: category), let place = await controller.contentPlace else { return }
    // Into the folder for finished ones, when there is one: the pattern's folders are inside it.
    let base = await controller.finalFolder.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? place.deletingLastPathComponent()
    let directory = rendered.folders.reduce(base) { $0.appending(path: $1, directoryHint: .isDirectory) }
    let changes = rendered.name != place.lastPathComponent || directory.standardizedFileURL != place.deletingLastPathComponent().standardizedFileURL
    do {
      try await relocate(id, to: directory, name: rendered.name)
      // A name that was taken there has a number now.
      let final = await controller.displayName
      if changes { state.note(done: String(localized: "Renamed to “\(final)”")) }
    } catch {
      state.note(problem: error.localizedDescription)
    }
  }

  private func unpackAfterwards(_ id: TorrentID, _ controller: TorrentController, _ place: UnpackPlace, _ state: inout AfterwardsState) async {
    // Large archives take long, and that's work until they're done (TransferWork.swift).
    let busy = beginWork(.unpack)
    defer { endWork(busy) }
    // What an interruption left of an earlier try.
    if let work = state.work {
      _ = await Task.detached { try? FileManager.default.removeItem(atPath: work) }.value
      state.work = nil
    }
    let work = categoryWork
    for file in await controller.finishedFiles() where !state.unpacked.contains(file.index) {
      guard controllers[id] != nil else { return }
      let name = file.url.lastPathComponent
      switch Unpacker.kind(of: name) {
      case .notAnArchive: continue
      case .unsupported(let kind): state.note(problem: UnpackError.unsupported(name, kind: kind).localizedDescription)
      case .archive(let format):
        let parent =
          switch place {
          case .besideArchive: file.url.deletingLastPathComponent()
          case .folder(let path): URL(filePath: path, directoryHint: .isDirectory)
          }
        let folder = parent.appending(path: ".swirl-unpacking-\(id.rawValue.prefix(12))-\(file.index)", directoryHint: .isDirectory)
        state.work = folder.path
        await controller.setAfterwards(state)
        let progress: @Sendable (Double) -> Void = { [weak self] value in
          let wakes = work.state.withLock { state in
            state.progress[id] = value
            guard ContinuousClock.now - state.lastProgressWake > .seconds(1) else { return false }
            state.lastProgressWake = .now
            return true
          }
          if wakes { Task { await self?.wake() } }
        }
        let source = file.url, base = Self.archiveBase(name)
        let result = await Task.detached(priority: .utility) {
          Result { try Unpacker.unpack(source, as: format, into: parent, named: base, work: folder, progress: progress) }
        }.value
        state.work = nil
        switch result {
        case .success(let outcome):
          state.note(done: String(localized: "Unpacked “\(name)”"))
          let left = outcome.leftOut.values.reduce(0, +)
          if left > 0 {
            state.note(problem: String(localized: "Some of “\(name)” wasn’t unpacked: links, paths that lead outside its folder, or files Swirl can’t read."))
          }
        case .failure(let error): state.note(problem: error.localizedDescription)
        }
      }
      state.unpacked.append(file.index)
      await controller.setAfterwards(state)
    }
  }

  /// "Film" for "Film.tar.gz".
  static func archiveBase(_ name: String) -> String {
    let lower = name.lowercased()
    for ending in [".tar.gz", ".tar.xz", ".tgz", ".txz", ".zip", ".tar", ".gz", ".xz"] where lower.hasSuffix(ending) && name.count > ending.count {
      return String(name.dropLast(ending.count))
    }
    return name
  }

  private func afterwardsRequest(_ id: TorrentID, _ controller: TorrentController, _ state: AfterwardsState) async -> AfterwardsRequest? {
    guard !state.isComplete else { return nil }
    let action: AfterwardsAction
    switch state.steps[state.next] {
    case .copyToCloud(let text): action = .copyToCloud(text)
    case .notify: action = .notify
    case .automation(let name): action = .automation(name)
    case .rename, .move, .unpack: return nil
    }
    return AfterwardsRequest(
      id: id, name: await controller.displayName, category: configuration.categories.category(await controller.categoryID)?.name, step: state.next,
      action: action, content: await controller.contentPlace, isHandedOver: state.isHandedOver == true, results: state.done, problems: state.problems)
  }

  /// What the app is asked to do now, after the transfers that finished. Ask once when the app starts; afterwards the
  /// requests come in `categoryEvents`.
  public func pendingAfterwards() async -> [AfterwardsRequest] {
    var requests: [AfterwardsRequest] = []
    for id in order {
      guard let controller = controllers[id], let state = await controller.afterwards, !state.isComplete, state.steps[state.next].isTheApps,
        let request = await afterwardsRequest(id, controller, state)
      else { continue }
      categoryWork.state.withLock { _ = $0.requested.insert("\(id.rawValue)#\(state.next)") }
      requests.append(request)
    }
    return requests
  }

  /// The app's answer to an `AfterwardsRequest`. What's next starts then.
  public func answerAfterwards(_ id: TorrentID, step: Int, _ answer: AfterwardsAnswer) async {
    guard let controller = controllers[id], var state = await controller.afterwards, state.next == step, !state.isComplete else { return }
    switch answer {
    case .handedOver:
      state.isHandedOver = true
      await controller.setAfterwards(state)
      return
    case .done:
      switch state.steps[step] {
      case .copyToCloud: state.note(done: String(localized: "Copied to the cloud"))
      case .automation(let name): state.note(done: String(localized: "Ran “\(name)”"))
      default: break
      }
    case .failed(let message): state.note(problem: message)
    }
    categoryWork.state.withLock { _ = $0.requested.remove("\(id.rawValue)#\(step)") }
    state.next += 1
    state.isHandedOver = nil
    await controller.setAfterwards(state)
    Task { await self.runAfterwards(id) }
  }

  /// Forgets what went wrong after these transfers finished, once the person has seen it.
  public func dismissAfterwards(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.dismissAfterwards() }
  }

  // MARK: Many at once

  /// Changes many transfers, one after another, with its progress in `categoryEvents`. Each one is noted in the library,
  /// so that a batch that moves files goes on after the app was closed. A transfer that's being unpacked waits.
  /// - Returns: The batch's ID, for undoing it.
  @discardableResult
  public func change(_ ids: [TorrentID], _ change: TransferChange) async -> String {
    var seen = Set<TorrentID>()
    let job = BatchJob(change: change, ids: ids.filter { seen.insert($0).inserted }.map(\.rawValue))
    categoryWork.state.withLock { $0.journal.jobs.append(job) }
    await saveBatches()
    categoryWork.continuation.yield(.batch(job.status))
    runBatches()
    return job.id
  }

  /// Puts transfers back the way they were before a batch, also where their files were. A batch is undone once.
  /// - Returns: The ID of the batch that undoes it, nil if that can't be done.
  @discardableResult
  public func undoBatch(_ id: String) async -> String? {
    let undo = categoryWork.state.withLock { state -> BatchJob? in
      guard let index = state.journal.jobs.firstIndex(where: { $0.id == id }), state.journal.jobs[index].finished != nil else { return nil }
      let original = state.journal.jobs[index]
      guard !original.before.isEmpty else { return nil }
      var undo = BatchJob(change: TransferChange(), ids: original.ids.filter { original.before[$0] != nil })
      undo.changes = original.before.mapValues(\.change)
      undo.undoes = id
      state.journal.jobs[index].before = [:]
      state.journal.jobs.append(undo)
      return undo
    }
    guard let undo else { return nil }
    await saveBatches()
    categoryWork.continuation.yield(.batch(undo.status))
    runBatches()
    return undo.id
  }

  /// Leaves the transfers that a batch hasn't reached yet as they are. What it changed can still be undone.
  public func cancelBatch(_ id: String) {
    categoryWork.state.withLock { _ = $0.cancelled.insert(id) }
  }

  /// Batches under way, and the last few that finished.
  public func batches() -> [BatchStatus] { categoryWork.state.withLock { $0.journal.jobs.map(\.status) } }

  func runBatches() {
    let starts = categoryWork.state.withLock { state -> Bool in
      guard !state.isRunningBatches, !state.isStopping, state.journal.jobs.contains(where: { $0.finished == nil }) else { return false }
      state.isRunningBatches = true
      return true
    }
    if starts { Task { await self.workOnBatches() } }
  }

  private func workOnBatches() async {
    // Changes to many transfers are work until the last one is done, also while one waits for its files (TransferWork.swift).
    let busy = beginWork(.batch)
    defer { endWork(busy) }
    while !categoryWork.state.withLock({ $0.isStopping }), let job = categoryWork.state.withLock({ $0.journal.jobs.first { $0.finished == nil } }) {
      await work(on: job)
    }
    categoryWork.state.withLock { $0.isRunningBatches = false }
    runBatches()
  }

  private func work(on start: BatchJob) async {
    var job = start
    var lastNote = ContinuousClock.now
    while job.next < job.ids.count {
      // Swirl is closing: the batch goes on from this transfer at the next start (TorrentSession+Moving.swift).
      if categoryWork.state.withLock({ $0.isStopping }) {
        store(job)
        await saveBatches()
        return
      }
      if categoryWork.state.withLock({ $0.cancelled.contains(job.id) }) {
        job.wasCancelled = true
        break
      }
      let id = TorrentID(rawValue: job.ids[job.next])
      let change = job.changes?[id.rawValue] ?? job.change
      if let controller = controllers[id] {
        while categoryWork.isBusy(id), controllers[id] != nil, !categoryWork.state.withLock({ $0.isStopping }) { try? await Task.sleep(for: .milliseconds(500)) }
        if categoryWork.state.withLock({ $0.isStopping }) { continue }
        if job.before[id.rawValue] == nil {
          job.before[id.rawValue] = await controller.currentValues
          // Noted before its files move, so that undoing the batch after Swirl was closed in the middle still puts them back.
          if change.movesFiles {
            store(job)
            await saveBatches()
          }
        }
        if let folder = await controller.apply(change) {
          // Something else may have started on its files a moment ago.
          while !categoryWork.claim(id), controllers[id] != nil { try? await Task.sleep(for: .milliseconds(500)) }
          do { try await relocate(id, to: folder) } catch { job.failures[id.rawValue] = error.localizedDescription }
          categoryWork.release(id)
        }
      } else {
        job.failures[id.rawValue] = SessionError.notFound.localizedDescription
      }
      job.next += 1
      store(job)
      // Every move is noted, and otherwise a few times a second, which is enough for what's quickly done again.
      if change.folder != nil || change.movesFiles || ContinuousClock.now - lastNote > .milliseconds(250) {
        lastNote = .now
        await saveBatches()
        categoryWork.continuation.yield(.batch(job.status))
      }
    }
    job.finished = Date()
    store(job)
    categoryWork.state.withLock {
      $0.journal.trim()
      $0.cancelled.remove(job.id)
    }
    await saveBatches()
    categoryWork.continuation.yield(.batch(job.status))
    requestQueueUpdate()
  }

  private func store(_ job: BatchJob) {
    categoryWork.state.withLock { state in
      if let index = state.journal.jobs.firstIndex(where: { $0.id == job.id }) { state.journal.jobs[index] = job }
    }
  }

  private func saveBatches() async {
    let journal = categoryWork.state.withLock { $0.journal }
    guard let data = try? JSONEncoder().encode(journal) else { return }
    do { try await database.setValue(data, for: BatchJournal.key) } catch { reportLibrary(error) }
  }

  // MARK: For the queue and the screens

  /// The rules of a transfer's category for the queue, which applies them. Nil means the general queue settings.
  public func queueRules(for id: TorrentID) async -> CategoryQueueRules? { await controllers[id]?.categoryQueueRules }

  /// What a set of rules would do with every transfer there is, before it's saved.
  /// - Parameter rule: The rule being tried, to say which transfers it decides.
  public func categoryPreview(_ settings: CategorySettings, trying rule: String? = nil) async -> [CategoryPreview] {
    var previews: [CategoryPreview] = []
    for id in order {
      guard let controller = controllers[id] else { continue }
      let facts = await controller.categoryFacts
      let decision = settings.decide(facts)
      let deciding = settings.decidingRule(facts)
      var proposed: String?
      if case .category(let category) = decision { proposed = category }
      previews.append(
        CategoryPreview(
          id: id, name: await controller.displayName, current: await controller.categoryID, proposed: proposed, rule: deciding?.id,
          isByTriedRule: rule != nil && deciding?.id == rule, isUndecided: decision == .undecided))
    }
    return previews
  }

  /// What a naming pattern would call these transfers, with the folders it makes, without changing anything.
  public func namePreview(_ pattern: String, for ids: [TorrentID], category: String? = nil) async -> [TorrentID: String] {
    var names: [TorrentID: String] = [:]
    for id in ids {
      guard let controller = controllers[id] else { continue }
      let current = await controller.categoryID
      let categoryName = configuration.categories.category(category ?? current)?.name
      guard let rendered = await controller.patternName(pattern, category: categoryName) else { continue }
      names[id] = (rendered.folders + [rendered.name]).joined(separator: "/")
    }
    return names
  }
}
