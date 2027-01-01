import Foundation
import Testing

@testable import DownloadKit

/// Which bytes each connection loads, how many connections there are, where they go, and what's kept for later.
@Suite("Planning")
struct PlanningTests {
  private let mb: Int64 = 1 << 20

  // MARK: Bytes

  @Test func rangesMergeAndSplit() {
    var ranges = ByteRanges([20..<30, 0..<10])
    #expect(ranges.ranges == [0..<10, 20..<30])
    ranges.insert(10..<20)
    #expect(ranges.ranges == [0..<30])
    ranges.insert(5..<8)
    ranges.insert(40..<40)
    ranges.insert(-5..<5)
    #expect(ranges.ranges == [0..<30])
    #expect(ranges.count == 30)
    ranges.remove(5..<25)
    #expect(ranges.ranges == [0..<5, 25..<30])
    #expect(ranges.gaps(in: 0..<40) == [5..<25, 30..<40])
    #expect(ranges.gaps(in: 26..<29).isEmpty)
    #expect(ranges.overlap(with: 3..<27) == [3..<5, 25..<27])
    #expect(ranges.end(from: 0) == 5)
    #expect(ranges.end(from: 7) == 7)
    #expect(ranges.end(from: 26) == 30)
    #expect(ranges.contains(0..<5))
    #expect(!ranges.contains(4..<6))
    #expect(ranges.contains(29))
    #expect(!ranges.contains(30))
    // The last byte of a file of 100 GB.
    let huge: Int64 = 100 << 30
    #expect(ByteRanges([0..<huge - 1]).gaps(in: 0..<huge) == [huge - 1..<huge])
  }

  @Test func rangesAreSavedAsPairs() throws {
    let ranges = ByteRanges([0..<5, 25..<30])
    let data = try JSONEncoder().encode(ranges)
    #expect(String(decoding: data, as: UTF8.self) == "[0,5,25,30]")
    #expect(try JSONDecoder().decode(ByteRanges.self, from: data) == ranges)
    // What a damaged file says is put in order, not trusted.
    #expect(throws: (any Error).self) { try JSONDecoder().decode(ByteRanges.self, from: Data("[5]".utf8)) }
    #expect(try JSONDecoder().decode(ByteRanges.self, from: Data("[10,5,20,30]".utf8)).ranges == [20..<30])
    #expect(try JSONDecoder().decode(ByteRanges.self, from: Data("[0,10,5,15]".utf8)).ranges == [0..<15])
    #expect(try JSONDecoder().decode(ByteRanges.self, from: Data("[-10,5]".utf8)).isEmpty)
  }

  @Test func piecesOfAFile() {
    let pieces = DownloadPieces(algorithm: .sha256, length: 100, hashes: Array(repeating: Data(repeating: 7, count: 32), count: 10))
    #expect(pieces.fits(size: 1_000))
    #expect(pieces.fits(size: 901))
    #expect(!pieces.fits(size: 900))
    #expect(!pieces.fits(size: 1_001))
    #expect(!DownloadPieces(algorithm: .sha256, length: 100, hashes: [Data(count: 20)]).fits(size: 100))
    #expect(!DownloadPieces(algorithm: .sha256, length: 0, hashes: []).fits(size: 0))
    #expect(pieces.range(0, size: 950) == 0..<100)
    #expect(pieces.range(9, size: 950) == 900..<950)
    #expect(pieces.touched(by: 0..<1, size: 1_000) == 0...0)
    #expect(pieces.touched(by: 99..<101, size: 1_000) == 0...1)
    #expect(pieces.touched(by: 950..<2_000, size: 1_000) == 9...9)
    #expect(pieces.touched(by: 0..<1_000, size: 1_000) == 0...9)
    #expect(pieces.touched(by: 1_000..<1_001, size: 1_000) == nil)
    #expect(pieces.touched(by: 5..<5, size: 1_000) == nil)
  }

  // MARK: Connections

  @Test func lanesHandOverTheirEnd() {
    let lane = Lane(id: 1, range: 0..<100)
    let first = lane.claim(30)
    #expect(first.offset == 0 && first.count == 30)
    #expect(lane.split(at: 50) == 50..<100)
    #expect(lane.end == 50)
    // What's claimed stays with it.
    let second = lane.claim(30)
    #expect(second.offset == 30 && second.count == 20)
    #expect(lane.remaining == 0)
    #expect(lane.split(at: 40) == nil)
    #expect(lane.cut() == nil)
    lane.restart(200..<300)
    #expect(lane.start == 200 && lane.position == 200 && lane.end == 300)
    _ = lane.claim(10)
    #expect(lane.split(at: 210) == nil)
    #expect(lane.split(at: 300) == nil)
    #expect(lane.cut() == 210..<300)
    #expect(lane.remaining == 0)
  }

  @Test func stretchesForNewConnections() {
    let planner = StretchPlanner()
    #expect(planner.next(gaps: [0..<100 * mb], lanes: [], newSpeed: 0, window: 0..<100 * mb) == .fresh(0..<100 * mb))
    // One connection has all of it: a new one that's as fast takes half of what's left, one three times as fast three quarters.
    let one = StretchPlanner.LaneView(id: 1, start: 0, position: 10 * mb, end: 100 * mb, speed: Double(mb))
    #expect(planner.next(gaps: [10 * mb..<100 * mb], lanes: [one], newSpeed: Double(mb), window: 0..<100 * mb) == .split(lane: 1, at: 55 * mb))
    #expect(planner.next(gaps: [10 * mb..<100 * mb], lanes: [one], newSpeed: Double(3 * mb), window: 0..<100 * mb) == .split(lane: 1, at: 34_078_720))
    // The one that would take longest is split.
    let slow = StretchPlanner.LaneView(id: 1, start: 0, position: 10 * mb, end: 50 * mb, speed: Double(mb))
    let fast = StretchPlanner.LaneView(id: 2, start: 50 * mb, position: 60 * mb, end: 100 * mb, speed: Double(10 * mb))
    #expect(
      planner.next(gaps: [10 * mb..<50 * mb, 60 * mb..<100 * mb], lanes: [fast, slow], newSpeed: Double(mb), window: 0..<100 * mb)
        == .split(lane: 1, at: 30 * mb))
    // Bytes that nobody loads come first, and a stream's stretches are short.
    let partial = StretchPlanner.LaneView(id: 1, start: 0, position: 2 * mb, end: 8 * mb, speed: Double(mb))
    #expect(planner.next(gaps: [2 * mb..<100 * mb], lanes: [partial], newSpeed: 0, window: 0..<100 * mb) == .fresh(8 * mb..<100 * mb))
    #expect(planner.next(gaps: [2 * mb..<100 * mb], lanes: [partial], newSpeed: 0, window: 0..<32 * mb, longest: 4 * mb) == .fresh(8 * mb..<12 * mb))
    // Too little left to be worth a request of its own.
    let nearlyDone = StretchPlanner.LaneView(id: 1, start: 0, position: 99 * mb, end: 100 * mb + mb / 2, speed: Double(mb))
    #expect(planner.next(gaps: [99 * mb..<100 * mb + mb / 2], lanes: [nearlyDone], newSpeed: Double(mb), window: 0..<100 * mb + mb / 2) == nil)
    // A stream's connections stay close to where it is.
    let ahead = StretchPlanner.LaneView(id: 1, start: 0, position: 40 * mb, end: 100 * mb, speed: Double(mb))
    #expect(planner.next(gaps: [40 * mb..<100 * mb], lanes: [ahead], newSpeed: Double(mb), window: 0..<32 * mb) == nil)
    // 100 GB, cut where writes stay aligned.
    let huge: Int64 = 100 << 30
    let whole = StretchPlanner.LaneView(id: 1, start: 0, position: 0, end: huge, speed: Double(10 * mb))
    #expect(planner.next(gaps: [0..<huge], lanes: [whole], newSpeed: Double(10 * mb), window: 0..<huge) == .split(lane: 1, at: huge / 2))
  }

  @Test func connectionsAreAddedWhileTheyHelp() {
    var controller = ConnectionController(settle: .seconds(1), gain: 1.12, retry: .seconds(30))
    let start = ContinuousClock.now
    func at(_ seconds: Double) -> ContinuousClock.Instant { start + .milliseconds(Int(seconds * 1_000)) }
    #expect(controller.advise(now: at(0), connections: 1, limit: 8, speed: 100, worthMore: true) == .add)
    // It measures before it decides again.
    #expect(controller.advise(now: at(0.5), connections: 2, limit: 8, speed: 300, worthMore: true) == .hold)
    #expect(controller.advise(now: at(1), connections: 2, limit: 8, speed: 200, worthMore: true) == .add)
    // The third made no difference, so it goes again, and that's where it stays for a while.
    #expect(controller.advise(now: at(2), connections: 3, limit: 8, speed: 210, worthMore: true) == .remove)
    #expect(controller.advise(now: at(3), connections: 2, limit: 8, speed: 200, worthMore: true) == .hold)
    #expect(controller.advise(now: at(20), connections: 2, limit: 8, speed: 200, worthMore: true) == .hold)
    #expect(controller.advise(now: at(33), connections: 2, limit: 8, speed: 200, worthMore: true) == .add)
    // Over the limit, such as after a server objected, one goes at once.
    #expect(controller.advise(now: at(33.1), connections: 3, limit: 1, speed: 200, worthMore: true) == .remove)
    // After a reset, it measures again before it adds.
    controller.reset(now: at(40))
    #expect(controller.advise(now: at(40.5), connections: 1, limit: 8, speed: 100, worthMore: true) == .hold)
    #expect(controller.advise(now: at(41), connections: 1, limit: 8, speed: 100, worthMore: true) == .add)
    // Nothing more to do, or the limit reached: it stays.
    var idle = ConnectionController(settle: .seconds(1))
    #expect(idle.advise(now: at(0), connections: 1, limit: 8, speed: 100, worthMore: false) == .hold)
    var full = ConnectionController(settle: .seconds(1))
    #expect(full.advise(now: at(0), connections: 2, limit: 2, speed: 100, worthMore: true) == .hold)
  }

  @Test func connectionsGoWhereTheyHelpMost() {
    let now = ContinuousClock.now
    func source(speed: Double = 0, connections: Int = 0, failures: Int = 0, priority: Int? = nil, limit: Int = 8) -> SourceStats {
      var stats = SourceStats(priority: priority, limit: limit)
      stats.speed = speed
      stats.connections = connections
      stats.failures = failures
      return stats
    }
    // One that nobody measured yet gets a turn.
    #expect(SourceChoice.pick([source(speed: 1_000_000, connections: 1), source()], now: now) == 1)
    // Otherwise the one that's fastest for one more connection.
    #expect(SourceChoice.pick([source(speed: 1_000_000, connections: 3), source(speed: 400_000)], now: now) == 1)
    #expect(SourceChoice.pick([source(speed: 1_000_000), source(speed: 400_000)], now: now) == 0)
    // Errors count against it.
    #expect(SourceChoice.pick([source(failures: 2), source()], now: now) == 1)
    // Ties go to the better priority, then to the first.
    #expect(SourceChoice.pick([source(priority: 2), source(priority: 1)], now: now) == 1)
    #expect(SourceChoice.pick([source(), source()], now: now) == 0)
    // Those that are dropped, waiting or full aren't asked.
    var dropped = source()
    dropped.isDropped = true
    var waiting = source()
    waiting.waitUntil = now + .seconds(10)
    let full = source(connections: 2, limit: 2)
    #expect(SourceChoice.pick([dropped, waiting, full], now: now) == nil)
    #expect(SourceChoice.pick([dropped, waiting, full, source(speed: 1)], now: now) == 3)
    // Without a checksum, only the place the first answer came from.
    #expect(SourceChoice.pick([source(speed: 10), source(speed: 1_000)], now: now, allowed: [0]) == 0)
  }

  @Test func waitsGrowAndVary() {
    for failures in 1...30 {
      let wait = SourceChoice.backoff(failures, first: .seconds(1), longest: .seconds(60))
      let seconds = min(pow(2, Double(failures - 1)), 60)
      #expect(wait >= .milliseconds(Int(seconds * 800)) && wait <= .milliseconds(Int(seconds * 1_200)))
    }
  }

  @Test func serversThatObjectGetOneConnection() {
    let notes = ServerNotes(total: 2)
    #expect(notes.limit(for: "files.test", standard: 8) == 8)
    notes.objected("files.test")
    #expect(notes.limit(for: "files.test", standard: 8) == 1)
    #expect(notes.limit(for: "other.test", standard: 8) == 8)
    // All downloads together.
    #expect(notes.takeConnection())
    #expect(notes.takeConnection())
    #expect(!notes.takeConnection())
    notes.giveConnection()
    #expect(notes.takeConnection())
  }

  // MARK: Memory and speed

  @Test func memoryIsCountedAndWaitedFor() async throws {
    let memory = DownloadMemoryLimit(limit: 1 << 20)
    let account = await memory.open("download", need: 0)
    let first = try #require(account.holdNow(700 << 10))
    #expect(account.holdNow(400 << 10) == nil)
    let waiting = Task { await account.hold(400 << 10) }
    #expect(memory.used == 700 << 10)
    first.release(.max)
    let second = await waiting.value
    #expect(second != nil)
    #expect(memory.used == 400 << 10)
    #expect(memory.mostUsed == 700 << 10)
    // More than there ever is can't be waited for.
    #expect(await account.hold(2 << 20) == nil)
    account.close()
    #expect(memory.used == 0)
    // A hold that's let go after its account closed gives nothing back twice.
    second?.release(.max)
    #expect(memory.used == 0)
    #expect(DownloadMemoryLimit(limit: 10).limit == 1 << 20)
  }

  @Test func aCancelledWaitEnds() async throws {
    let memory = DownloadMemoryLimit(limit: 1 << 20)
    let account = await memory.open("download", need: 0)
    let held = try #require(account.holdNow(1 << 20))
    let waiting = Task { await account.hold(512 << 10) }
    waiting.cancel()
    #expect(await waiting.value == nil)
    held.release(.max)
    #expect(memory.used == 0)
  }

  @Test func speedLimits() async {
    let limit = DownloadSpeedLimit()
    #expect(limit.bytesPerSecond == nil)
    // Without a limit, nothing waits.
    await limit.take(1 << 30)
    limit.set(0)
    #expect(limit.bytesPerSecond == nil)
    limit.set(-5)
    #expect(limit.bytesPerSecond == nil)
    limit.set(1_000)
    #expect(limit.bytesPerSecond == 1_000)
    // A second's worth goes at once, the next has to wait for its second. Slower machines only take longer.
    let limited = DownloadSpeedLimit(bytesPerSecond: 1 << 20)
    let start = ContinuousClock.now
    for _ in 0..<32 { await limited.take(64 << 10) }
    #expect(ContinuousClock.now - start >= .milliseconds(800))
  }

  // MARK: What's kept for later

  @Test func savedStateOfEarlierVersionsOpens() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let journal = Journal(folder: scratch.state)
    let request = DownloadRequest(id: DownloadID("old-1"), url: try #require(URL(string: "https://files.test/a.zip")), destination: .folder(scratch.downloads))
    var saved = SavedDownload(request: request, position: 0)
    saved.state = .downloading
    saved.done = ByteRanges([0..<100])
    try journal.save(saved)
    #expect(journal.load().map(\.request.id) == [DownloadID("old-1")])
    #expect(journal.load().first?.done == ByteRanges([0..<100]))

    // What an earlier version wrote: some of the fields, one of them in a form that can't be read, and one it didn't know.
    let written = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(saved)) as? [String: Any])
    let requestFields = try #require(written["request"] as? [String: Any]).filter { ["id", "mirrors", "destination"].contains($0.key) }
    let old: [String: Any] = ["request": requestFields, "state": "downloading", "done": "broken", "future": 1]
    try JSONSerialization.data(withJSONObject: old).write(to: scratch.state.appending(path: "old-1.json"))
    // One that can't be read at all, one under another name, and one that was being written when the app ended.
    try Data("not json".utf8).write(to: scratch.state.appending(path: "garbage.json"))
    try JSONEncoder().encode(saved).write(to: scratch.state.appending(path: "other.json"))
    try Data("{".utf8).write(to: scratch.state.appending(path: "old-2.json.new"))

    let loaded = journal.load()
    #expect(loaded.map(\.request.id) == [DownloadID("old-1")])
    #expect(loaded.first?.state == .downloading)
    #expect(loaded.first?.done.isEmpty == true)
    #expect(loaded.first?.request.looksForChecksumFile == true)
    #expect(loaded.first?.request.mirrors.first?.url.absoluteString == "https://files.test/a.zip")
    // What can't be read is left as it is.
    #expect(FileManager.default.fileExists(atPath: scratch.state.appending(path: "garbage.json").path))
    journal.remove(DownloadID("old-1"))
    #expect(journal.load().isEmpty)
  }
}
