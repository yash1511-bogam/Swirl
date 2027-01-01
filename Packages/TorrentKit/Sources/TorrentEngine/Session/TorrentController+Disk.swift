import Foundation

/// What a transfer's controller knows about its disk, besides what its storage knows.
struct ControllerDisk: Sendable {
  /// Why it waits for room on its drive, while it does.
  var shortage: SpaceShortage?
  /// What it still needs on its drive, and when that was worked out.
  var estimate: SpaceEstimate?
  var estimated: ContinuousClock.Instant?
  /// The storage that was told about the transfer's files and memory. A link gets a new one once its files are known.
  var prepared: ObjectIdentifier?
  /// The storage that the queue found room for, or that was looked at once a link's files were known.
  var fitted: ObjectIdentifier?
  var isReserving = false
  /// While zeros are written for full reservation, how far that got. Nothing is downloaded meanwhile.
  var filling: Double?
  /// Files whose space was reserved, or that the drive can't reserve, in this run.
  var reserved: Set<Int> = []
  /// Whether the activity says already that the drive can't set space aside.
  var toldUnsupported = false
  /// What the drive had free when it said it was full. It only tries again once more than that is free, so that a drive
  /// that counts differently than it writes doesn't make it start and stop all the time.
  var freeWhenFull: Int64?
}

/// Not enough room on a drive.
struct SpaceShortage: Sendable, Hashable {
  var drive: String
  /// What has to be freed before the transfer goes on.
  var missing: Int64

  var message: String {
    let size = ByteCountFormatter.string(fromByteCount: max(missing, 0), countStyle: .file)
    return String(localized: "Waiting for room on “\(drive)”: \(size) more is needed.")
  }
}

/// A transfer on this device and its drive: what its storage needs to collect writes and check pieces as they arrive,
/// reserving space, writes that failed, and waiting for room. A transfer only starts where everything it still has to
/// write fits next to the reserve and what others on the same drive still write (TorrentSession+Disk.swift). It pauses
/// when its drive is full or has less than the reserve left, and the queue starts it again once there's room.
extension TorrentController {
  var diskSettings: DiskSettings { environment.configuration().disk.tidied }

  /// Once its files are in place: its storage hears what it needs, and the space of its wanted files is reserved. Called
  /// by `createEmptyFiles` when it starts and when its place is decided, and once a link's files are known.
  func prepareDisk(_ wanted: Set<Int>) {
    guard let disk = storage as? DiskStorage, resume.destination == nil, let info, hasPlace else { return }
    diskState.shortage = nil
    diskState.freeWhenFull = nil
    diskState.prepared = ObjectIdentifier(disk)
    let memory = transferMemory
    Task { await disk.prepareWriting(info: info, memory: memory) }
    reserveSpace(wanted)
  }

  /// Reserves the space of wanted files that don't have it yet, the way the settings say. The full way writes zeros, a part
  /// at a time, and nothing of the transfer is downloaded until that's done, so that zeros never land where its data is.
  func reserveSpace(_ wanted: Set<Int>) {
    let mode = diskSettings.reservation
    guard mode != .off, !diskState.isReserving, isRunning, !isFinished, let disk = storage as? DiskStorage, let info else { return }
    let files = wanted.filter { info.files.indices.contains($0) && !info.files[$0].isPadding && info.files[$0].length > 0 && !diskState.reserved.contains($0) }.sorted()
    guard !files.isEmpty else { return }
    diskState.isReserving = true
    if mode == .full { holdDownloads(true) }
    Task { [weak self] in
      var step = ReservationStep.done
      var failure: (any Error)?
      do {
        if mode == .quick {
          step = try await disk.reserveQuickly(files)
        } else {
          while true {
            step = try await disk.reserveFully(files)
            guard case .more(let part) = step, await self?.filled(part) == true else { break }
          }
        }
      } catch {
        failure = error
      }
      await self?.reserved(files, step, failure)
    }
  }

  /// How far writing zeros got. False once the transfer stopped: the rest is written when it starts again.
  func filled(_ part: Double) -> Bool {
    guard isRunning else { return false }
    diskState.filling = part
    environment.stateChanged()
    return true
  }

  func reserved(_ files: [Int], _ step: ReservationStep, _ failure: (any Error)?) async {
    diskState.isReserving = false
    if diskState.filling != nil { holdDownloads(false) }
    if let disk = storage as? DiskStorage { await disk.spaceChanged() }
    if let failure {
      guard isRunning else { return }
      if failure is DiskFull { return await waitForSpace(isFull: true) }
      return fail(failure.localizedDescription)
    }
    switch step {
    case .done: diskState.reserved.formUnion(files)
    case .unsupported:
      // It isn't asked again in this run.
      diskState.reserved.formUnion(files)
      if !diskState.toldUnsupported {
        diskState.toldUnsupported = true
        log(.info, String(localized: "This drive can’t set space aside, so files grow as they download."))
      }
    case .more: break
    }
    environment.stateChanged()
  }

  /// While zeros are written, nothing is asked for.
  func holdDownloads(_ isHeld: Bool) {
    if isHeld {
      diskState.filling = 0
      picker?.allowedPieces = []
    } else {
      diskState.filling = nil
      picker?.allowedPieces = nil
      for peer in peers.values { fillRequests(peer) }
    }
  }

  /// Another way of reserving space was chosen.
  func reservationChanged() {
    diskState.reserved = []
    reserveSpace(wantedFiles)
  }

  // MARK: Room on the drive

  /// About every ten seconds while it runs: a link whose files are known now is prepared, pieces whose blocks couldn't be
  /// written are asked for again, files that are wanted now get their space, and it waits for room when its drive has less
  /// than the reserve left while it still has to write, or when a link's files turn out not to fit.
  func spaceTick() async {
    guard isRunning, resume.destination == nil, let disk = storage as? DiskStorage, info != nil, hasPlace else { return }
    if diskState.prepared != ObjectIdentifier(disk) { prepareDisk(wantedFiles) }
    let problems = await disk.takeWriteProblems()
    forgetLost(problems.lost)
    if let problem = problems.problem, !(problem is DiskFull) { return fail(problem.localizedDescription) }
    reserveSpace(wantedFiles)
    guard !isFinished, diskState.filling == nil, let estimate = await disk.spaceEstimate(wanted: wantedFiles), isRunning else { return }
    diskState.estimate = estimate
    diskState.estimated = .now
    let reserve = diskSettings.reserve
    // A link only knew its files once it ran, so it's looked at now as if it was starting.
    let mustFit = diskState.fitted != ObjectIdentifier(disk)
    diskState.fitted = ObjectIdentifier(disk)
    let isShort = estimate.need > 0 && (estimate.free < reserve || mustFit && estimate.need + reserve > estimate.free)
    if problems.problem is DiskFull || isShort { await waitForSpace(estimate, isFull: problems.problem is DiskFull) }
  }

  /// Writing failed. Pieces whose waiting blocks were lost come again from their start. A full drive pauses the transfer
  /// until there's room; anything else stops it with the error, as before.
  func diskWriteFailed(_ failure: DiskWriteFailure) async {
    ProblemLog.note(.disk, failure.underlying)
    forgetLost(failure.lost)
    guard isRunning else { return }
    if failure.isFull { await waitForSpace(isFull: true) } else { fail(failure.localizedDescription) }
  }

  /// After progress was recorded: complete files lose their ending, and what couldn't be written is dealt with.
  func diskRecorded(_ have: Data?, _ storage: (any TorrentStorage)?) async {
    guard let disk = storage as? DiskStorage else { return }
    await disk.removeEndings(complete: have)
    let problems = await disk.takeWriteProblems()
    forgetLost(problems.lost)
    guard isRunning, let problem = problems.problem else { return }
    if problem is DiskFull { await waitForSpace(isFull: true) } else { fail(problem.localizedDescription) }
  }

  /// A piece whose waiting blocks were dropped because they couldn't be written fails its check through nobody's fault. It's
  /// asked for again, and no peer is blamed.
  func diskDropped(_ piece: Int) async -> Bool {
    guard let disk = storage as? DiskStorage, await disk.wasDropped(piece) else { return false }
    picker?.markFailed(piece)
    return true
  }

  func forgetLost(_ pieces: [Int]) {
    guard !pieces.isEmpty else { return }
    for piece in pieces { picker?.forget(piece) }
    if isRunning { for peer in peers.values { fillRequests(peer) } }
  }

  /// Its drive is full, or has less than the reserve left: it stops, and waits in the queue until there's room.
  /// - Parameter isFull: The drive refused to take more.
  func waitForSpace(_ known: SpaceEstimate? = nil, isFull: Bool = false) async {
    guard isRunning else { return }
    var estimate = known
    if estimate == nil, let disk = storage as? DiskStorage { estimate = await disk.spaceEstimate(wanted: wantedFiles) }
    if isFull { diskState.freeWhenFull = estimate?.free ?? 0 }
    let reserve = diskSettings.reserve
    // At least a little, so that it says what's wrong also when the drive counts differently than the files do.
    let missing = max((estimate?.need ?? 0) + reserve - (estimate?.free ?? 0), Self.retryMargin)
    let shortage = SpaceShortage(drive: estimate?.driveName ?? URL(filePath: resume.savePath).lastPathComponent, missing: missing)
    diskState.estimate = nil
    guard isRunning else { return }
    log(.warning, shortage.message)
    stop()
    diskState.shortage = shortage
    environment.stateChanged()
  }

  // MARK: For the queue

  /// How much more than when the drive said it was full has to be free before a transfer tries again.
  static let retryMargin: Int64 = 64 << 20

  /// What it needs on its drive before it may start, for the queue. Nil if that doesn't matter: it runs already, is
  /// finished, goes to the cloud or doesn't know its files yet. What its files need is worked out every 15 seconds at most,
  /// what's free every two.
  func spaceToStart() async -> SpaceEstimate? {
    guard !isRunning, resume.destination == nil, info != nil, hasPlace, !isFinished, let disk = storage as? DiskStorage else { return nil }
    var estimate: SpaceEstimate?
    if let known = diskState.estimate, let at = diskState.estimated, ContinuousClock.now - at < .seconds(15) {
      estimate = known
      if let space = await disk.freeSpace() { estimate?.free = space.free }
    } else {
      estimate = await disk.spaceEstimate(wanted: wantedFiles)
      diskState.estimate = estimate
      diskState.estimated = .now
    }
    if let floor = diskState.freeWhenFull { estimate?.mustExceed = floor + Self.retryMargin }
    return estimate
  }

  /// What it still writes on its drive while it runs, for others on the same drive that want to start.
  var runningNeed: SpaceEstimate? { isRunning && resume.destination == nil && !isFinished ? diskState.estimate : nil }

  /// What the queue found: room, or how much is missing.
  func noteSpace(_ shortage: SpaceShortage?) {
    diskState.shortage = shortage
    if shortage == nil, let disk = storage as? DiskStorage { diskState.fitted = ObjectIdentifier(disk) }
  }

  /// Why it waits for room on its drive, or how far reserving space got, in the words people see. The queue's own reason
  /// goes first.
  var spaceNotice: String? {
    if isRunning, let part = diskState.filling {
      let done = part.formatted(.percent.precision(.fractionLength(0)))
      return String(localized: "Reserving space for the download: \(done)")
    }
    guard !isRunning, resume.userState == .active, errorMessage == nil, queueWait == nil, let shortage = diskState.shortage else { return nil }
    return shortage.message
  }
}
