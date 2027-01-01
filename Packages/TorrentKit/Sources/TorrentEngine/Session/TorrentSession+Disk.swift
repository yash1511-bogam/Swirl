import Foundation

/// The session and the drives: which transfers fit where they're saved, settings for writing that apply at once, and the
/// folder for unfinished downloads.
extension TorrentSession {
  /// Asked by the queue before it runs a transfer. It only starts where everything it still has to write fits, together
  /// with what the others on the same drive still write and the reserve. One that doesn't fit waits and says how much room
  /// is missing, and the queue looks again every few seconds, so that it starts by itself once there's room.
  func spaceAllowsStart(_ controller: TorrentController) async -> Bool {
    guard let need = await controller.spaceToStart(), need.need > 0 || need.mustExceed > 0 else { return true }
    var others: Int64 = 0
    for id in order where id != controller.id {
      guard let other = controllers[id], let running = await other.runningNeed, running.drive == need.drive else { continue }
      others += running.need
    }
    // After the drive said it was full, also more than it had then.
    let missing = max(need.need + others + configuration.disk.tidied.reserve - need.free, need.mustExceed - need.free)
    guard missing > 0 else {
      await controller.noteSpace(nil)
      return true
    }
    await controller.noteSpace(SpaceShortage(drive: need.driveName, missing: missing))
    lookAgainForMemory()
    return false
  }

  /// Another way of reserving space applies to the transfers that run, at once. The reserve is used by the queue the next
  /// time it looks, and the folder for unfinished downloads and the ending by transfers added from now on.
  func diskSettingsChanged(from old: DiskSettings, to new: DiskSettings) async {
    guard old.reservation != new.reservation else { return }
    for id in order { await controllers[id]?.reservationChanged() }
  }

  /// The folder for a transfer's unfinished files on this device: its category's own, or else the general one. Nil if
  /// there's none, or if something of its name is in its own folder already, which may be an earlier download of it that
  /// the check then finds there.
  static func unfinishedFolder(_ own: String?, name: String, final: String, configuration: SessionConfiguration) -> String? {
    if let own { return own }
    guard let general = configuration.disk.tidied.unfinishedFolder else { return nil }
    if let safe = PathSanitizer.component(name), Relocation.exists(URL(filePath: final, directoryHint: .isDirectory).appending(path: safe)) { return nil }
    return general
  }

  /// A transfer in no category downloads into the general folder for unfinished downloads, and moves to its own folder
  /// once it's finished (`planAfterwards`, with the safe move of `Relocation`).
  static func useUnfinishedFolder(_ resume: inout ResumeState, configuration: SessionConfiguration) {
    guard resume.destination == nil, resume.category?.finalFolder == nil,
      let unfinished = unfinishedFolder(nil, name: resume.name, final: resume.savePath, configuration: configuration),
      URL(filePath: unfinished).standardizedFileURL != URL(filePath: resume.savePath).standardizedFileURL
    else { return }
    var state = resume.category ?? TransferCategoryState()
    state.finalFolder = resume.savePath
    resume.category = state
    resume.savePath = unfinished
  }
}
