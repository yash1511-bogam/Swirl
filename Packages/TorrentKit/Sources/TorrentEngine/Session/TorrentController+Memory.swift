import Foundation

/// What a transfer's controller knows about its memory, besides its account in the budget.
struct ControllerMemory: Sendable {
  /// Why it waits for memory while it runs, in the words people see.
  var notice: String?
  /// Its pieces turned out not to fit in this device's memory, next to what its destination needs.
  var isTooLarge = false
}

/// Every running transfer has an account in the memory budget, named after its ID. What waits for its peers is counted
/// there, and for a transfer to a destination also its pieces and what its sink keeps. The account is promised what the
/// transfer needs at least, so that it always gets on. A transfer to a destination only starts once that can be
/// promised, and otherwise waits in the queue and says why. When it stops, for whatever reason, the account is closed and
/// everything goes back at once.
extension TorrentController {
  /// The transfer's account in the budget.
  var transferMemory: TransferMemory { TransferMemory(budget: environment.memory, owner: id.rawValue) }

  /// Whether its pieces are kept in memory on their way somewhere else.
  var goesToDestination: Bool { resume.destination != nil }

  /// What it's called, for who's using how much.
  var memoryName: String { resume.name }

  /// What its account has to be promised: room for its peers, and for a transfer to a destination what one piece and
  /// its sink need, or for pieces too large for that, the blocks that pass through. Nil if its pieces can't pass at all. A
  /// link that has no metadata yet only needs room for its peers until it knows how large its pieces are.
  var memoryNeed: Int? {
    // Copies of what's saved here need room for their sinks too, once it's known what there is to send.
    guard goesToDestination, let info else { return TransferNeeds.peers + (info == nil ? 0 : copiesMemoryNeed) }
    if memoryState.isTooLarge { return nil }
    // A sink for each of its places.
    let route = StreamingStorage.route(for: info, files: filesToSend, sink: streamSinkNeed, in: environment.memory)
    return StreamingStorage.needNow(route, version: info.version, sink: streamSinkNeed, in: environment.memory)
  }

  /// The files that are still to arrive at the destination.
  var filesToSend: Set<Int> { wantedFiles.subtracting(resume.stream?.finished ?? []) }

  /// What its pieces need on this device on their way, when they're too large for memory and wait there. Nil if they
  /// pass through memory, whole or block by block.
  var temporarySpace: TemporarySpace? {
    // Pieces that fit in memory never wait on the device, and this is asked often.
    guard goesToDestination, let info, info.pieceLength > environment.memory.largestPieceInMemory else { return nil }
    return PieceSpill.space(for: info, files: filesToSend, largestInMemory: environment.memory.largestPieceInMemory)
  }

  /// Asked by the queue before it starts this transfer. Pieces that wait on this device need room there too, which the
  /// queue looks for again every few seconds.
  func memoryAllowsStart() -> Bool {
    guard !isRunning, goesToDestination, info != nil, !isFinished else { return true }
    guard let need = memoryNeed else { return false }
    if temporarySpace?.isEnough == false { return false }
    return environment.memory.canOpen(transferMemory.owner, guaranteed: need)
  }

  /// Why it waits for memory, if it does, in the words people see. It's worked out afresh each time, so that it's never
  /// left over from an earlier moment.
  var memoryNotice: String? {
    if isRunning { return memoryState.notice }
    guard goesToDestination, resume.userState == .active, errorMessage == nil, info != nil, !isFinished else { return nil }
    guard let need = memoryNeed else { return StreamingStorage.tooLargeNotice }
    // How much room is missing on this device.
    if let problem = temporarySpace?.problem { return problem }
    if environment.memory.pressure == .critical { return Self.shortOfMemoryNotice }
    guard !environment.memory.canOpen(transferMemory.owner, guaranteed: need) else { return nil }
    // What the system has left lowered what may be used, rather than other transfers.
    return environment.memory.isLowOnFreeMemory ? Self.shortOfMemoryNotice : StreamingStorage.waitingNotice
  }

  static var shortOfMemoryNotice: String { String(localized: "This device is short of memory.") }

  /// Opens its account as it starts.
  /// - Returns: False if a transfer to a destination can't be promised what it needs, which then waits in the queue.
  func openMemory() -> Bool {
    let budget = environment.memory, owner = transferMemory.owner
    memoryState.notice = nil
    guard let need = memoryNeed else { return false }
    if budget.open(owner, guaranteed: need) { return true }
    // Peers make do with what's shared, and a link first finds out what it is.
    guard !goesToDestination || info == nil else { return false }
    return budget.open(owner, guaranteed: 0)
  }

  /// Gives back everything the transfer had counted, at once.
  func closeMemory() {
    environment.memory.close(transferMemory.owner)
    memoryState.notice = nil
  }

  /// Pieces that didn't fit before may fit on what the settings now say this device is.
  func memoryClassChanged() { memoryState.isTooLarge = false }

  /// Before pieces go to a destination, what they need has to be promised. A link only knows how large its pieces are
  /// once its metadata has arrived. If that's too much now, the transfer goes back to the queue and waits there.
  func memoryAllowsStream() -> Bool {
    let budget = environment.memory, owner = transferMemory.owner
    if let need = memoryNeed, (budget.guaranteed(to: owner) ?? 0) >= need || budget.open(owner, guaranteed: need, creating: false) { return true }
    picker?.allowedPieces = []
    // Not at once, because it may be starting right now.
    Task { [weak self] in _ = await self?.stop() }
    return false
  }

  /// What its stream says about memory.
  func memoryChanged(_ event: StreamingStorage.Event) async {
    switch event {
    case .waitingForMemory(let notice):
      // Events can arrive late, so it's only shown while it's still true.
      if await stream?.isWaitingForMemory == true { memoryState.notice = notice }
    case .piecesTooLarge:
      // It can't go on, also later: it waits in the queue, which says why.
      memoryState.isTooLarge = true
      picker?.allowedPieces = []
      stop()
    case .waitingForSpace:
      // There isn't room on this device for its pieces. It waits in the queue, which says how much is missing and starts
      // it again once there's room.
      picker?.allowedPieces = []
      stop()
    default:
      memoryState.notice = nil
    }
  }

  /// Takes room that others gave back for the next pieces, about once a second.
  func memoryTick() async {
    guard isRunning, let stream else { return }
    await proveOrSpill(stream)
    if await stream.grow() { await updateWindow() }
  }

  /// The system is short of memory. At a warning, pieces that nothing was asked for yet give their room back, so nothing
  /// new is started. At a serious one, everything that wasn't checked goes, and only what's sent next stays, so that
  /// sending goes on. Room is only given back from the end of the window, and what was dropped is asked for again once
  /// there's room. Nothing that arrived at the destination is lost.
  func memoryPressure(_ level: MemoryBudget.Pressure) async {
    guard level > .normal, isRunning, let stream, let started = picker?.piecesInProgress, let checking = picker?.piecesBeingChecked else { return }
    let candidates = await stream.droppable(level, started: started, checking: checking)
    guard !candidates.isEmpty else { return }
    // From here on nothing more is asked for them, and what still arrives for them is wasted rather than checked.
    var forgotten = Set<Int>()
    for piece in candidates where picker?.forget(piece) == true { forgotten.insert(piece) }
    let allowed = picker?.allowedPieces?.filter { !forgotten.contains($0) }
    picker?.allowedPieces = allowed
    for peer in peers.values {
      for request in peer.outstanding.keys.filter({ forgotten.contains($0.piece) }) {
        peer.outstanding[request] = nil
        peer.send(.cancel(request))
      }
    }
    await stream.drop(forgotten)
    await updateWindow()
  }

  /// A piece whose room was given back while its last blocks arrived wasn't kept, so it couldn't be checked. Nobody is
  /// blamed for it, and it's asked for again.
  func wasDropped(_ piece: Int) async -> Bool {
    guard let stream, await !stream.holds(piece) else { return false }
    _ = picker?.markFailed(piece)
    return true
  }
}
