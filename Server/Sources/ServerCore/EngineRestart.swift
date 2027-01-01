import Foundation

/// A person's engine that starts again by itself after a restore. What a backup brings for the settings and the feeds only
/// goes in place when the engine starts (`BackupStore.applyPending`), so once `backup.restore` or `import.run` left something
/// waiting for that, the server starts the engine again at once: its transfers stop and are saved as when the server stops, and
/// go on by themselves afterwards. It doesn't while the server stops, while the engine isn't running, or while it does work that
/// a new start would cut off, such as writing a backup or making a torrent. The answer then says that the settings and feeds come
/// back at the next start, and why. A restore that finishes while the engine starts again already goes in with that start.
public enum EngineRestart {
  /// The calls after which something may wait for the engine's next start.
  public static let afterwards: Set<String> = ["backup.restore", "import.run"]

  /// Calls whose work ends with the engine and can't simply be asked for again: a backup or an automatic copy being written or
  /// read, an export or a repair, another restore or import, a torrent being made, and files that move in the cloud.
  public static let cutOff: Set<String> = [
    "backup.create", "backup.makeCopy", "backup.open", "backup.export", "backup.repair", "backup.restore", "import.scan", "import.preview",
    "import.run", "torrent.create", "sync.run", "cloud.upload", "cloud.copy", "cloud.move", "cloud.delete",
  ]

  /// Why the engine doesn't start again now.
  public enum Delay: String, Sendable, Equatable, CaseIterable {
    /// The server stops: its next start puts everything in place.
    case stopping
    /// The engine isn't running.
    case notRunning
    /// The engine does work that a new start would cut off.
    case busy
  }

  public enum Decision: Sendable, Equatable {
    /// Nothing waits for a new start.
    case nothing
    case restart
    /// The engine starts again already, after an earlier restore, and that start takes this one's settings and feeds too: it
    /// stops only after this call was answered.
    case underWay
    case later(Delay)
  }

  /// - Parameters:
  ///   - waits: Whether something waits for the engine's next start.
  ///   - isRestarting: Whether the engine starts again already (`Supervisor.restart`).
  ///   - work: What the engine does with backups now (`backups.work.kind`), if anything.
  ///   - calls: The methods of the calls the engine still has to answer.
  public static func decide(waits: Bool, isStopping: Bool, isRestarting: Bool = false, isRunning: Bool, work: String?, calls: [String]) -> Decision {
    guard waits else { return .nothing }
    if isStopping { return .later(.stopping) }
    if isRestarting { return .underWay }
    if !isRunning { return .later(.notRunning) }
    if work != nil || calls.contains(where: cutOff.contains) { return .later(.busy) }
    return .restart
  }

  /// Whether the engine answered without an error.
  public static func succeeded(_ answer: Data) -> Bool { okValue(answer) != nil }

  /// Whether a restore's summary says that settings or feeds wait for the next start (the bridge's `needsRestart`).
  public static func waits(_ answer: Data) -> Bool { (okValue(answer)?["needsRestart"] as? Bool) == true }

  /// What `backup.state` says: whether something waits for the next start, and what's under way.
  public static func backupFacts(_ answer: Data) -> (waits: Bool, work: String?) {
    guard let state = okValue(answer) else { return (false, nil) }
    let work = (state["work"] as? [String: Any]).map { ($0["kind"] as? String) ?? "work" }
    return ((state["waitsForRestart"] as? Bool) == true, work)
  }

  /// The answer with what happens to the settings and feeds: `restarts` is true when the engine starts again now, also when
  /// that start was under way already (`restartUnderWay`), and the bridge's `needsRestart` stays true only when they wait for a
  /// later start, which `restartLater` explains. An answer that failed, or whose value isn't an object, stays as it was.
  public static func answer(_ answer: Data, _ decision: Decision) -> Data {
    guard decision != .nothing, var value = okValue(answer) else { return answer }
    switch decision {
    case .nothing: return answer
    case .restart:
      value["needsRestart"] = false
      value["restarts"] = true
    case .underWay:
      value["needsRestart"] = false
      value["restarts"] = true
      value["restartUnderWay"] = true
    case .later(let delay):
      value["needsRestart"] = true
      value["restarts"] = false
      value["restartLater"] = delay.rawValue
    }
    return (try? JSONSerialization.data(withJSONObject: ["ok": value], options: [.withoutEscapingSlashes])) ?? answer
  }

  /// The members of `{"ok": {…}}`, or nil for an error or a value that isn't an object.
  private static func okValue(_ answer: Data) -> [String: Any]? {
    guard let envelope = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any], envelope["error"] == nil else { return nil }
    return envelope["ok"] as? [String: Any]
  }
}
