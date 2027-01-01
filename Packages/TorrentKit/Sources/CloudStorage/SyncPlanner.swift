import Foundation

/// One file on one side of a one-way sync, by its path inside the synced folder.
public struct SyncEntry: Codable, Sendable, Hashable {
  /// Such as "Films/Sintel.mp4", with "/" between folders on every system.
  public var path: String
  public var size: Int64
  public var modified: Date?

  public init(path: String, size: Int64, modified: Date? = nil) {
    self.path = path
    self.size = size
    self.modified = modified
  }
}

/// How a file was on both sides the last time they were in step, so that only what changed since goes the next time.
public struct SyncRecord: Codable, Sendable, Hashable {
  public var source: SyncEntry
  /// Where it is at the destination, which can differ in case from the source's path.
  public var destination: SyncEntry

  public init(source: SyncEntry, destination: SyncEntry) {
    self.source = source
    self.destination = destination
  }
}

/// What one sync knows of earlier runs.
public struct SyncState: Codable, Sendable, Hashable {
  /// By the path at the source, in lower case.
  public var records: [String: SyncRecord] = [:]

  public init(records: [String: SyncRecord] = [:]) { self.records = records }

  public static func key(_ path: String) -> String { path.lowercased() }
  public subscript(path: String) -> SyncRecord? {
    get { records[Self.key(path)] }
    set { records[Self.key(path)] = newValue }
  }
}

/// What the person chose. Both are off until they turn them on: nothing is replaced or deleted without their saying so.
public struct SyncOptions: Codable, Sendable, Hashable {
  /// Files that changed at the source since the last time replace their copy at the destination, if that's unchanged.
  public var replacesChanged = false
  /// Files that were deleted at the source since the last time are deleted at the destination too, to its bin where it has one.
  public var mirrorsDeletions = false
  /// Files whose names begin with a dot, which systems hide.
  public var includesHidden = false

  public init(replacesChanged: Bool = false, mirrorsDeletions: Bool = false, includesHidden: Bool = false) {
    self.replacesChanged = replacesChanged
    self.mirrorsDeletions = mirrorsDeletions
    self.includesHidden = includesHidden
  }
}

/// What happens to one file, and why it's left alone if it is.
public struct SyncStep: Codable, Sendable, Hashable, Identifiable {
  public enum Action: String, Codable, Sendable {
    /// New at the source, or gone at the destination.
    case copy
    /// Changed at the source, and replacing is on.
    case replace
    /// Gone from the source, and deletions go along.
    case delete
    /// Nothing happens to it.
    case leave
  }

  public enum Reason: String, Codable, Sendable {
    /// The same on both sides as the last time.
    case unchanged
    /// There at the destination already, as large as at the source, from before this sync knew it.
    case alreadyThere
    /// Changed at the source, but replacing is off.
    case replacingOff
    /// Changed at the destination since the last time, or there already and different. That's never replaced.
    case changedThere
    /// Gone from the source, but deletions don't go along.
    case deletingOff
  }

  public var action: Action
  public var reason: Reason?
  public var source: SyncEntry?
  public var destination: SyncEntry?

  /// Its path at the source, or at the destination for a deletion.
  public var path: String { source?.path ?? destination?.path ?? "" }
  public var id: String { path }
  /// What goes over the network for it.
  public var bytes: Int64 { action == .copy || action == .replace ? source?.size ?? 0 : 0 }

  public var explanation: String {
    switch (action, reason) {
    case (.copy, _): String(localized: "New, or missing at the destination")
    case (.replace, _): String(localized: "Changed here since the last sync")
    case (.delete, _): String(localized: "Deleted here since the last sync")
    case (.leave, .unchanged?), (.leave, nil): String(localized: "Unchanged")
    case (.leave, .alreadyThere?): String(localized: "Already there")
    case (.leave, .replacingOff?): String(localized: "Changed, but replacing is off")
    case (.leave, .changedThere?): String(localized: "Changed at the destination, so it’s left as it is")
    case (.leave, .deletingOff?): String(localized: "Deleted, but deleting is off")
    }
  }
}

/// What a sync would do, for the preview and for running it.
public struct SyncPlan: Codable, Sendable, Hashable {
  public var steps: [SyncStep]
  public var made: Date

  public init(steps: [SyncStep], made: Date = .now) {
    self.steps = steps
    self.made = made
  }

  public var copies: [SyncStep] { steps.filter { $0.action == .copy } }
  public var replacements: [SyncStep] { steps.filter { $0.action == .replace } }
  public var deletions: [SyncStep] { steps.filter { $0.action == .delete } }
  /// What's left alone, without what's simply unchanged.
  public var left: [SyncStep] { steps.filter { $0.action == .leave && $0.reason != .unchanged && $0.reason != .alreadyThere } }
  public var unchanged: Int { steps.filter { $0.action == .leave && ($0.reason == .unchanged || $0.reason == .alreadyThere) }.count }
  public var bytes: Int64 { steps.reduce(0) { $0 + $1.bytes } }
  /// Whether running it would change anything.
  public var hasWork: Bool { steps.contains { $0.action != .leave } }
}

/// Decides what a one-way sync does, from both sides as they are now and as they were the last time. Pure, so the tests and
/// every system decide the same. Only files are compared: folders come with them.
public enum SyncPlanner {
  /// Times that differ this little are the same: FAT and FTP keep two seconds at most.
  static let tolerance: TimeInterval = 2

  public static func plan(source: [SyncEntry], destination: [SyncEntry], state: SyncState, options: SyncOptions) -> SyncPlan {
    let source = source.filter { isIncluded($0.path, options) }
    let destination = destination.filter { isIncluded($0.path, options) && !$0.path.hasSuffix(".part") }
    // Destinations that don't tell "A" from "a" have one file for both.
    var there: [String: SyncEntry] = [:]
    for entry in destination where there[SyncState.key(entry.path)] == nil { there[SyncState.key(entry.path)] = entry }
    var steps: [SyncStep] = []
    var seen = Set<String>()
    for file in source.sorted(by: { $0.path < $1.path }) {
      let key = SyncState.key(file.path)
      guard seen.insert(key).inserted else { continue }
      let existing = there[key], record = state[file.path]
      guard let existing else {
        steps.append(SyncStep(action: .copy, source: file))
        continue
      }
      if let record {
        let changedHere = isChanged(file, since: record.source), changedThere = isChanged(existing, since: record.destination)
        switch (changedHere, changedThere) {
        case (_, true): steps.append(SyncStep(action: .leave, reason: .changedThere, source: file, destination: existing))
        case (true, false):
          steps.append(
            options.replacesChanged
              ? SyncStep(action: .replace, source: file, destination: existing)
              : SyncStep(action: .leave, reason: .replacingOff, source: file, destination: existing))
        case (false, false): steps.append(SyncStep(action: .leave, reason: .unchanged, source: file, destination: existing))
        }
      } else if existing.size == file.size {
        steps.append(SyncStep(action: .leave, reason: .alreadyThere, source: file, destination: existing))
      } else {
        // Someone else's file, or one from before: only the person can decide about it, not a setting.
        steps.append(SyncStep(action: .leave, reason: .changedThere, source: file, destination: existing))
      }
    }
    // What was in step before and is gone from the source now. What this sync never put there is none of its business.
    for (key, record) in state.records.sorted(by: { $0.key < $1.key }) where !seen.contains(key) {
      guard let existing = there[SyncState.key(record.destination.path)] else { continue }
      if isChanged(existing, since: record.destination) {
        steps.append(SyncStep(action: .leave, reason: .changedThere, destination: existing))
      } else {
        steps.append(
          options.mirrorsDeletions
            ? SyncStep(action: .delete, destination: existing) : SyncStep(action: .leave, reason: .deletingOff, destination: existing))
      }
    }
    return SyncPlan(steps: steps)
  }

  /// What's known once a step went well, or was found in step: the record of a file goes, or comes, or is the new one.
  public static func settle(_ step: SyncStep, arrived: SyncEntry?, in state: inout SyncState) {
    switch step.action {
    case .delete:
      if let path = step.destination?.path { state.records = state.records.filter { $0.value.destination.path.lowercased() != path.lowercased() } }
    case .copy, .replace:
      if let source = step.source, let arrived { state[source.path] = SyncRecord(source: source, destination: arrived) }
    case .leave:
      // Unchanged and already there are in step now. What changed at either side stays as it was known.
      if let source = step.source, let destination = step.destination, step.reason == .unchanged || step.reason == .alreadyThere {
        state[source.path] = SyncRecord(source: source, destination: destination)
      }
    }
  }

  /// Records of files that are gone from both sides only take up room.
  public static func tidy(_ state: inout SyncState, source: [SyncEntry], destination: [SyncEntry]) {
    let here = Set(source.map { SyncState.key($0.path) }), there = Set(destination.map { SyncState.key($0.path) })
    state.records = state.records.filter { here.contains($0.key) || there.contains(SyncState.key($0.value.destination.path)) }
  }

  static func isChanged(_ entry: SyncEntry, since known: SyncEntry) -> Bool {
    if entry.size != known.size { return true }
    guard let now = entry.modified, let then = known.modified else { return false }
    return abs(now.timeIntervalSince(then)) > tolerance
  }

  /// Hidden files only with the option, and never what systems keep next to files for themselves.
  static func isIncluded(_ path: String, _ options: SyncOptions) -> Bool {
    let parts = path.split(separator: "/")
    guard let name = parts.last, !parts.isEmpty else { return false }
    if [".DS_Store", "Thumbs.db", "desktop.ini", "Icon\r"].contains(String(name)) { return false }
    return options.includesHidden || !parts.contains { $0.hasPrefix(".") }
  }
}
