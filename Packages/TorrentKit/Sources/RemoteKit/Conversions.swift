import Foundation
import Synchronization

/// One file that the host converts for one device while it plays (Docs/REMOTE.md, "Converting while it plays"). What the
/// converter writes becomes a playlist that grows (HLS, "index.m3u8"): its beginning ("init.mp4") and parts of a few seconds
/// ("0.m4s", "1.m4s", …), which the device reads through the connection like any stream, with `stream.read` and `part`. It only
/// converts a little ahead of what's read, keeps a few parts in memory, and ends when nobody reads it for a while.
actor RemoteConversion {
  struct Limits: Sendable, Hashable {
    var parts = ConvertedParts.Limits()
    /// Parts made ahead of the one read last.
    var ahead = 8
    /// The parts kept in memory, those played already going first.
    var memory = 32 << 20
    /// Parts listed at most, about a day of them.
    var listed = 20_000
    /// Until the first part is there, such as while a torrent's pieces arrive.
    var firstPart: Duration = .seconds(150)
    var idleTime: Duration = .seconds(120)
    /// How long a read waits for a part that's still being made.
    var readTime: Duration = .seconds(30)
  }

  static let playlistName = "index.m3u8"
  static let playlistType = "application/vnd.apple.mpegurl"
  static let beginningName = "init.mp4"
  /// No part is longer, which a playlist may not change while it grows (`ConvertedParts.Limits.longest`).
  static let targetLength = 10

  let profile: String
  let start: Double
  private let run: any RemoteConverterRun
  private let limits: Limits
  /// Tells whoever opened it, once, that it's over.
  private let ended: @Sendable () async -> Void
  private var cutter: ConvertedParts
  private var beginning: Data?
  private var kept: [Int: Data] = [:]
  private var memory = 0
  /// Every part's length, also of those that aren't kept any more, since the playlist lists them all.
  private var lengths: [Double] = []
  private var listing = ""
  private var isOver = false
  private var problem: RemoteFailure?
  /// The part read last.
  private var wanted = 0
  private var lastUse = ContinuousClock.now
  private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
  private var room: CheckedContinuation<Void, Never>?
  private var watch: Task<Void, Never>?
  private(set) var length: Double?
  private nonisolated let stopped = Mutex(false)

  init(run: any RemoteConverterRun, profile: String, start: Double, limits: Limits = Limits(), ended: @escaping @Sendable () async -> Void) {
    self.run = run
    self.profile = profile
    self.start = start
    self.limits = limits
    self.ended = ended
    cutter = ConvertedParts(limits: limits.parts)
  }

  nonisolated var isStopped: Bool { stopped.withLock { $0 } }

  /// Starts reading what the converter writes, and waits until the first part is there.
  func begin() async throws {
    Task { await pump() }
    let deadline = ContinuousClock.now + limits.firstPart
    while beginning == nil || lengths.isEmpty {
      if isOver || isStopped { throw problem ?? RemoteConversionRequest.failed }
      let left = deadline - ContinuousClock.now
      guard left > .zero else { throw RemoteConversionRequest.tooSlow }
      await changed(within: left)
    }
    lastUse = .now
    watch = Task { await watchUse() }
  }

  /// Ends it, and with it the converter. It returns once the converter's place is free.
  func stop() async {
    guard stopped.withLock({ isStopped in
      defer { isStopped = true }
      return !isStopped
    })
    else { return }
    watch?.cancel()
    makeRoom()
    notify()
    await run.stop()
    kept = [:]
    memory = 0
    await ended()
  }

  // MARK: Reading

  /// A piece of the playlist (`part` nil or "index.m3u8"), of its beginning, or of one of its parts.
  func read(part: String?, offset: Int64, length count: Int) async throws -> RemoteStreams.Piece {
    guard !isStopped else { throw RemoteStreams.gone }
    lastUse = .now
    switch part {
    case nil, .some(Self.playlistName):
      var text = listing
      if isOver, problem == nil { text += "#EXT-X-ENDLIST\n" }
      return Self.slice(Data((Self.playlistHead + text).utf8), offset, count, type: Self.playlistType)
    case .some(Self.beginningName):
      guard let beginning else { throw RemoteStreams.gone }
      return Self.slice(beginning, offset, count, type: profile == "audio" ? "audio/mp4" : "video/mp4")
    default:
      guard let part, let index = Self.index(of: part) else { throw RemoteError.invalidArgument("part") }
      if index >= lengths.count {
        // A player only asks for what the playlist lists, but one may be a little early.
        guard index < lengths.count + limits.ahead, !isOver else { throw RemoteStreams.gone }
        wanted = max(wanted, index - 1)
        makeRoom()
        let deadline = ContinuousClock.now + limits.readTime
        while index >= lengths.count, !isOver, !isStopped {
          let left = deadline - ContinuousClock.now
          guard left > .zero else { throw RemoteError.busy }
          await changed(within: left)
        }
      }
      // One that was let go of to make room: the device starts converting again from there.
      guard let data = kept[index] else { throw problem ?? RemoteStreams.gone }
      wanted = index
      trim()
      makeRoom()
      lastUse = .now
      return Self.slice(data, offset, count, type: profile == "audio" ? "audio/mp4" : "video/mp4")
    }
  }

  static let playlistHead =
    "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(targetLength)\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:EVENT\n"
    + "#EXT-X-START:TIME-OFFSET=0\n#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"\(beginningName)\"\n"

  /// "12.m4s" is part 12.
  static func index(of name: String) -> Int? {
    guard name.hasSuffix(".m4s") else { return nil }
    let digits = name.dropLast(4)
    guard !digits.isEmpty, digits.count <= 6, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    return Int(digits)
  }

  static func slice(_ data: Data, _ offset: Int64, _ count: Int, type: String) -> RemoteStreams.Piece {
    let start = Int(min(max(offset, 0), Int64(data.count)))
    let end = min(start + max(count, 0), data.count)
    return RemoteStreams.Piece(data: Data(data[data.startIndex + start..<data.startIndex + end]), size: Int64(data.count), type: type)
  }

  // MARK: Making the parts

  private func pump() async {
    while !isStopped {
      await waitForRoom()
      guard !isStopped, let data = await run.read(), !isStopped else { break }
      do {
        for part in try cutter.add(data) { deliver(part) }
      } catch {
        problem = RemoteConversionRequest.failed
        break
      }
      if beginning == nil, let found = cutter.beginning {
        beginning = found
        notify()
      }
      if length == nil { length = await run.length() }
      if lengths.count >= limits.listed { break }
    }
    if !isStopped, problem == nil, lengths.count < limits.listed, let last = cutter.finish() { deliver(last) }
    if lengths.isEmpty, problem == nil { problem = RemoteConversionRequest.failed }
    if length == nil { length = await run.length() }
    isOver = true
    notify()
    // Its place is free for another one as soon as it's done; what it made is still read.
    await run.stop()
  }

  private func deliver(_ part: ConvertedParts.Part) {
    let index = lengths.count
    kept[index] = part.data
    memory += part.data.count
    lengths.append(part.length)
    listing += "#EXTINF:" + String(format: "%.5f", part.length) + ",\n\(index).m4s\n"
    trim()
    notify()
  }

  /// Lets go of parts that were played, while there are more than the memory allows.
  private func trim() {
    for index in kept.keys.sorted() where memory > limits.memory && index < wanted - 1 {
      memory -= kept.removeValue(forKey: index)?.count ?? 0
    }
  }

  /// The converter waits, and with it what it reads, while enough is made ahead. Two parts ahead are always made, whatever their size.
  private func waitForRoom() async {
    while !isStopped, lengths.count - wanted > limits.ahead || memory > limits.memory && lengths.count > wanted + 2 {
      await withCheckedContinuation { room = $0 }
    }
  }

  private func makeRoom() {
    room?.resume()
    room = nil
  }

  /// Ends it once nobody read it for a while, such as when a device went away without closing it.
  private func watchUse() async {
    while !isStopped {
      // Often enough to end it soon after its idle time, also a short one.
      guard (try? await Task.sleep(for: min(.seconds(10), limits.idleTime / 4))) != nil else { return }
      if ContinuousClock.now - lastUse > limits.idleTime {
        // From a task of its own, which isn't cancelled with this one: what it tells the engine has to arrive.
        Task { await stop() }
        return
      }
    }
  }

  /// Waits until something changes, at most `time`.
  private func changed(within time: Duration) async {
    let id = UUID()
    let timer = Task { [weak self] in
      guard (try? await Task.sleep(for: time)) != nil else { return }
      await self?.wake(id)
    }
    await withCheckedContinuation { waiting[id] = $0 }
    timer.cancel()
  }

  private func wake(_ id: UUID) { waiting.removeValue(forKey: id)?.resume() }

  private func notify() {
    let all = waiting.values
    waiting = [:]
    for one in all { one.resume() }
  }
}

/// The conversions a host runs for its devices, by the streams that stand for them (`RemoteEngine+Converting.swift`). Each one
/// is only read by the device it was opened for, and a device has at most two.
actor RemoteConversions {
  struct Entry: Sendable {
    let device: UUID
    let stream: RemoteStream
    let conversion: RemoteConversion
    /// The engine's address that it converts, and the method that gave it, which say what the engine is told once it ends.
    let address: String
    let opener: String
    /// What the device asked to play: a new conversion of the same replaces this one.
    let file: String
    let opened: Date
  }

  static let perDevice = 2
  static let readsAtOnce = 4

  private var entries: [String: Entry] = [:]
  private var reading: [UUID: Int] = [:]

  var count: Int { entries.count }

  /// Keeps a conversion that began, and gives back those of this device that it replaces: one of the same file, and the
  /// oldest beyond `perDevice`.
  func add(_ entry: Entry) -> [Entry] {
    var replaced = entries.values.filter { $0.device == entry.device && $0.file == entry.file }
    let others = entries.values.filter { $0.device == entry.device && $0.file != entry.file }.sorted { $0.opened < $1.opened }
    replaced += others.prefix(max(others.count - (Self.perDevice - 1), 0))
    entries[entry.stream.id] = entry
    return replaced
  }

  func entry(_ id: String, for device: UUID) -> Entry? {
    guard let entry = entries[id.lowercased()], entry.device == device else { return nil }
    return entry
  }

  /// This device's conversions of a file, before a new one of it begins.
  func entries(of file: String, for device: UUID) -> [Entry] { entries.values.filter { $0.device == device && $0.file == file } }

  func entries(notOf devices: Set<UUID>) -> [Entry] { entries.values.filter { !devices.contains($0.device) } }

  func remove(_ id: String) -> Entry? { entries.removeValue(forKey: id) }

  /// A piece of a conversion of this device, or nil when the stream isn't one.
  func read(_ id: String, part: String?, offset: Int64, length: Int, for device: UUID) async throws -> RemoteStreamChunk? {
    guard let entry = entry(id, for: device) else { return nil }
    guard offset >= 0, offset <= 1 << 53 else { throw RemoteError.invalidArgument("offset") }
    guard length > 0 else { throw RemoteError.invalidArgument("length") }
    guard reading[device, default: 0] < Self.readsAtOnce else { throw RemoteError.busy }
    reading[device, default: 0] += 1
    defer {
      let left = reading[device, default: 1] - 1
      reading[device] = left > 0 ? left : nil
    }
    let piece = try await entry.conversion.read(part: part, offset: offset, length: min(length, 1 << 20))
    return RemoteStreamChunk(data: piece.data, offset: offset, size: piece.size, type: piece.type)
  }
}
