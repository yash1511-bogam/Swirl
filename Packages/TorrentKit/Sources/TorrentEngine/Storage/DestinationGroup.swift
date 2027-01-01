import Foundation

/// Several places that get the same files from one download, such as two clouds. Each file goes to all of them at
/// once, side by side, so the slowest one sets the pace of the upload, and the buffer on this device makes up for the
/// difference to the download. Every member keeps its own checkpoint and its own place for each file: one that forgot an
/// unfinished file starts that file again by itself while the others go on from where they got to, one that has all of a
/// file isn't sent it again, and a file only counts as arrived once it arrived everywhere.
struct DestinationGroup: TorrentDestination {
  struct Member: Sendable {
    let destination: any TorrentDestination
    let isTemporary: @Sendable (any Error) -> Bool
  }

  /// An error of one member, which says which one it was.
  struct MemberFailure: Error, LocalizedError {
    let member: Int
    let error: any Error
    var errorDescription: String? { error.localizedDescription }
  }

  /// What one member has of a file: what it needs to go on, or, once it has all of it, where it is.
  struct Saved: Codable, Equatable, Sendable {
    var checkpoint: Data?
    var place: String?
    var check: FileCheck?
    var isDone: Bool { place != nil }
  }

  /// A group never has more members than this, whatever is read back.
  static let most = 8
  private static let mark = "group:"

  let members: [Member]

  init(_ members: [Member]) { self.members = Array(members.prefix(Self.most)) }

  // MARK: What's kept of a file

  /// Each member's part of a checkpoint, as many as there are members. One that can't be read says nothing, so that
  /// every member starts that file again rather than trusting it.
  static func members(of checkpoint: Data?, count: Int) -> [Saved] {
    let read = checkpoint.flatMap { try? JSONDecoder().decode([Saved].self, from: $0) } ?? []
    return (0..<count).map { read.indices.contains($0) ? read[$0] : Saved() }
  }

  static func checkpoint(_ members: [Saved]) -> Data? {
    guard members.contains(where: { $0.checkpoint != nil || $0.isDone }) else { return nil }
    return try? JSONEncoder().encode(Array(members.prefix(most)))
  }

  /// The places of a file at every member, as `StreamProgress.places` keeps them.
  static func place(_ places: [String?]) -> String {
    let data = (try? JSONEncoder().encode(Array(places.prefix(most)))) ?? Data("[]".utf8)
    return mark + String(decoding: data, as: UTF8.self)
  }

  /// Nil for every member if the text isn't a group's, as for a file from before its place was noted.
  static func places(in text: String?, count: Int) -> [String?] {
    guard let text, text.hasPrefix(mark), text.utf8.count <= 64 << 10,
      let read = try? JSONDecoder().decode([String?].self, from: Data(text.dropFirst(mark.count).utf8))
    else { return Array(repeating: nil, count: count) }
    return (0..<count).map { read.indices.contains($0) ? read[$0] : nil }
  }

  // MARK: Destination

  func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink {
    let saved = Self.members(of: checkpoint, count: members.count)
    var sinks: [any TorrentFileSink] = []
    for (index, member) in members.enumerated() {
      if let place = saved[index].place {
        sinks.append(Arrived(place: place, check: saved[index].check ?? .notChecked, size: size))
        continue
      }
      do {
        sinks.append(try await member.destination.open(path, size: size, resuming: saved[index].checkpoint))
      } catch {
        // Files that were only just begun aren't left behind. Those that are continued keep their checkpoints.
        for (opened, sink) in sinks.enumerated() where saved[opened].checkpoint == nil && !saved[opened].isDone { await sink.cancel() }
        guard error is UnfinishedFileIsGone else { throw MemberFailure(member: index, error: error) }
        // Only this one starts again: what the others have stays theirs.
        var rest = saved
        rest[index] = Saved()
        throw UnfinishedFileIsGone(error, remaining: Self.checkpoint(rest))
      }
    }
    var starts: [Int64] = []
    for sink in sinks { starts.append(min(max(await sink.start, 0), size)) }
    return GroupSink(path: path, size: size, members: members.map(\.destination), sinks: sinks, starts: starts)
  }

  func delete(_ path: [String], size: Int64, place: String?) async throws {
    let places = Self.places(in: place, count: members.count)
    for (index, member) in members.enumerated() { try await member.destination.delete(path, size: size, place: places[index]) }
  }

  func problem(with error: any Error) -> DestinationProblem? {
    guard let failure = error as? MemberFailure, members.indices.contains(failure.member) else { return nil }
    let member = members[failure.member]
    return DestinationProblem.of(failure.error, at: member.destination, isTemporary: member.isTemporary)
  }

  /// Each file goes to all of them at once, so only as many files go side by side as the one that takes the fewest.
  var filesAtOnce: Int { members.map { $0.destination.filesAtOnce }.min() ?? 1 }

  /// Whether one of the members' problems passes by itself.
  func isTemporary(_ error: any Error) -> Bool {
    guard let failure = error as? MemberFailure, members.indices.contains(failure.member) else { return false }
    return members[failure.member].isTemporary(failure.error)
  }

  /// A member that has all of the file already.
  private struct Arrived: TorrentFileSink {
    let place: String
    let check: FileCheck
    let size: Int64
    var start: Int64 { size }
    func write(_ data: Data) async throws {}
    func finish() async throws {}
    func cancel() async {}
    func checkpoint() async -> Data? { nil }
  }
}

/// Sends a file to every member of a group at once.
private final class GroupSink: TorrentFileSink {
  private struct State {
    /// Where the next bytes belong.
    var position: Int64
    /// Members that have all of the file, with where it is and how sure they are.
    var done: [Int: (place: String, check: FileCheck)] = [:]
  }

  private let path: [String]
  private let size: Int64
  private let members: [any TorrentDestination]
  private let sinks: [any TorrentFileSink]
  /// Where each member's part of the file continues.
  private let starts: [Int64]
  private let state: Locked<State>

  init(path: [String], size: Int64, members: [any TorrentDestination], sinks: [any TorrentFileSink], starts: [Int64]) {
    self.path = path
    self.size = size
    self.members = members
    self.sinks = sinks
    self.starts = starts
    var initial = State(position: starts.min() ?? size)
    // A member that has all of it never gets anything of it again, also if the others fail.
    for (index, sink) in sinks.enumerated() where starts[index] >= size { initial.done[index] = (sink.place, sink.check) }
    state = Locked(initial)
  }

  var start: Int64 { get async { state.withLock { $0.position } } }
  var memoryNeed: Int { sinks.reduce(0) { $0 + $1.memoryNeed } }
  var place: String {
    let done = state.withLock { $0.done }
    return DestinationGroup.place(sinks.indices.map { done[$0]?.place ?? sinks[$0].place })
  }
  /// The least sure of all of them.
  var check: FileCheck {
    let done = state.withLock { $0.done }
    let checks = sinks.indices.map { done[$0]?.check ?? sinks[$0].check }
    if checks.contains(.notChecked) { return .notChecked }
    return checks.contains(.sizeMatches) ? .sizeMatches : .checked
  }

  func write(_ data: Data) async throws { try await send(data, hold: nil) }
  /// The first member that takes the bytes keeps their room. The others copy what they keep into room of their own, which
  /// the promise for the group's `memoryNeed` makes sure of.
  func write(_ data: Data, counted hold: MemoryHold) async throws { try await send(data, hold: hold) }

  private func send(_ data: Data, hold: MemoryHold?) async throws {
    let (at, done) = state.withLock { ($0.position, Set($0.done.keys)) }
    do {
      try await withThrowingTaskGroup(of: Void.self) { group in
        var room = hold
        for (index, sink) in sinks.enumerated() where !done.contains(index) {
          // A member that got further before skips what it has.
          let skip = Int(min(max(starts[index] - at, 0), Int64(data.count)))
          guard skip < data.count else { continue }
          let part = skip == 0 ? data : data[(data.startIndex + skip)...]
          let given = room
          room = nil
          group.addTask {
            do {
              if let given { try await sink.write(part, counted: given) } else { try await sink.write(part) }
            } catch {
              throw DestinationGroup.MemberFailure(member: index, error: error)
            }
          }
        }
        room?.release()
        try await group.waitForAll()
      }
    } catch let failure as DestinationGroup.MemberFailure where failure.error is UnfinishedFileIsGone {
      throw await gone(failure)
    }
    state.withLock { $0.position = at + Int64(data.count) }
  }

  func finish() async throws {
    let done = state.withLock { Set($0.done.keys) }
    do {
      try await withThrowingTaskGroup(of: Void.self) { group in
        for (index, sink) in sinks.enumerated() where !done.contains(index) {
          group.addTask { [state] in
            do { try await sink.finish() } catch { throw DestinationGroup.MemberFailure(member: index, error: error) }
            state.withLock { $0.done[index] = (sink.place, sink.check) }
          }
        }
        try await group.waitForAll()
      }
    } catch let failure as DestinationGroup.MemberFailure where failure.error is UnfinishedFileIsGone {
      throw await gone(failure)
    }
  }

  /// One member forgot what it had of the file: only that one starts again, and the others keep theirs.
  private func gone(_ failure: DestinationGroup.MemberFailure) async -> UnfinishedFileIsGone {
    var saved = await savedMembers(except: failure.member)
    if saved.indices.contains(failure.member) { saved[failure.member] = DestinationGroup.Saved() }
    return UnfinishedFileIsGone(failure.error, remaining: DestinationGroup.checkpoint(saved))
  }

  private func savedMembers(except skipped: Int? = nil) async -> [DestinationGroup.Saved] {
    let done = state.withLock { $0.done }
    var saved: [DestinationGroup.Saved] = []
    for (index, sink) in sinks.enumerated() {
      if let arrived = done[index] {
        saved.append(DestinationGroup.Saved(place: arrived.place, check: arrived.check))
      } else {
        saved.append(DestinationGroup.Saved(checkpoint: index == skipped ? nil : await sink.checkpoint()))
      }
    }
    return saved
  }

  /// Removes the file everywhere, also from members that have all of it, because it doesn't count as arrived anywhere.
  func cancel() async {
    let done = state.withLock { $0.done }
    for (index, sink) in sinks.enumerated() {
      if let arrived = done[index] {
        try? await members[index].delete(path, size: size, place: arrived.place)
      } else {
        await sink.cancel()
      }
    }
  }

  func checkpoint() async -> Data? { DestinationGroup.checkpoint(await savedMembers()) }
}
