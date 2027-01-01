import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// Whether the memory run goes, from the environment, so that ordinary test runs stay quick. `SWIRL_MEMORY_RUN=1`
/// runs it, and `SWIRL_MEMORY_RUN_REPORT` is a file that gets one line of JSON for each piece size. With xcodebuild their
/// names begin with `TEST_RUNNER_`.
enum MemoryRun {
  static var environment: [String: String] { ProcessInfo.processInfo.environment }

  static var isRequested: Bool {
    guard let text = environment["SWIRL_MEMORY_RUN"]?.trimmingCharacters(in: .whitespaces) else { return false }
    return !text.isEmpty && text != "0"
  }

  static var report: URL? { environment["SWIRL_MEMORY_RUN_REPORT"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) } }

  /// What one piece size showed.
  struct Line: Codable {
    var pieceLength: Int
    var transfers: Int
    var bytes: Int
    var seconds: Double
    /// The process's memory before the transfers began, and the most it had while they ran, as the system counts it.
    var baseline: UInt64
    var peak: UInt64
    /// What the downloading session's budget counted at the most, and what it may.
    var budgetPeak: Int
    var budget: Int
    var allowed: UInt64
  }

  static func append(_ line: Line) {
    guard let report, let data = try? JSONEncoder().encode(line) else { return }
    if !FileManager.default.fileExists(atPath: report.path) { #expect(FileManager.default.createFile(atPath: report.path, contents: nil)) }
    guard let handle = try? FileHandle(forWritingTo: report) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: data + Data("\n".utf8))
  }
}

/// The process's own memory, as the system counts it, against the memory budget: ten transfers at once that really
/// move data, from a seed over the loopback interface straight to a destination as the cloud is one, for every piece size
/// from 16 KB to 256 MB. The engine checks every piece before it goes on, and the destination counts what arrives.
///
/// The memory is what the system charges the process (`phys_footprint` on Apple's systems, `VmRSS` in `/proc/self/status`
/// on Linux and Android), read twenty times a second while the transfers run. It has to stay within the memory it had
/// before they began, plus both sessions' budgets, plus `fixedAmount`. It moves about 10 GB in all and takes many
/// minutes, so it runs only with `SWIRL_MEMORY_RUN`, on the reliability workflow's machine.
@Suite("Memory against the budget", .serialized, .enabled(if: MemoryRun.isRequested, "Set SWIRL_MEMORY_RUN=1"))
struct MemoryRunTests {
  static let mb = 1 << 20
  /// What the downloading session may count: a phone's budget, the smallest there is, so that it's the budget that limits.
  static let budget = MemoryClass.phone.ceiling
  /// The seeding session reads from the disk and keeps little, within a budget of its own in the same process.
  static let seedBudget = 32 << 20
  /// What the process may hold beyond both budgets while ten transfers run, which the budget doesn't count because it isn't
  /// a buffer of the transfers: what the allocator keeps of memory that was given back, before it returns it to the system;
  /// each connection's own few blocks between the socket and the piece they belong to, at both ends; the two libraries'
  /// database caches; the threads' stacks; and what the transfers know of their torrents and peers. The number is set before
  /// the first run and is corrected once with its numbers (Docs/PERFORMANCE.md), then kept.
  static let fixedAmount: UInt64 = 64 << 20
  /// How long all of one size may take, so that a hang fails instead of waiting.
  static let patience: Duration = .seconds(20 * 60)

  /// How long each transfer is: enough pieces that several are on their way at once, and not so many that the largest sizes
  /// move more than a few gigabytes. The last piece is shorter, as it usually is.
  static func length(pieceLength: Int) -> Int {
    switch pieceLength {
    case ...(1 << 20): return 8 * mb - pieceLength / 3
    case ...(16 << 20): return 4 * pieceLength - pieceLength / 3
    default: return 2 * pieceLength - pieceLength / 3
    }
  }

  /// A torrent of one file full of zeros, which takes no room on the disk and is quick to hash in any size.
  static func zeros(_ name: String, length: Int, pieceLength: Int) throws -> Data {
    let count = (length + pieceLength - 1) / pieceLength
    let full = Hashing.sha1(Data(count: pieceLength))
    let last = length - (count - 1) * pieceLength
    var hashes = Data()
    for index in 0..<count { hashes += index == count - 1 && last != pieceLength ? Hashing.sha1(Data(count: last)) : full }
    let info: [Data: BencodeValue] = [
      Data("name".utf8): .bytes(Data(name.utf8)), Data("piece length".utf8): .integer(Int64(pieceLength)), Data("pieces".utf8): .bytes(hashes),
      Data("length".utf8): .integer(Int64(length)),
    ]
    return Metainfo(info: try TorrentInfo.parse(rawInfo: Bencode.encode(.dictionary(info))), trackerTiers: []).encoded()
  }

  /// The most memory the process had while it ran, read again and again until it's stopped.
  final class Sampler: Sendable {
    private let state = Mutex<(peak: UInt64, isRunning: Bool)>((0, true))
    private let task = Mutex<Task<Void, Never>?>(nil)

    static func now() -> UInt64? {
      let resources = ProcessResources.current()
      return resources.footprint ?? resources.resident
    }

    func start() {
      let task = Task.detached { [self] in
        while self.state.withLock({ $0.isRunning }) {
          if let value = Self.now() { self.state.withLock { $0.peak = max($0.peak, value) } }
          try? await Task.sleep(for: .milliseconds(50))
        }
      }
      self.task.withLock { $0 = task }
    }

    func stop() async -> UInt64 {
      state.withLock { $0.isRunning = false }
      await task.withLock { $0 }?.value
      if let value = Self.now() { state.withLock { $0.peak = max($0.peak, value) } }
      return state.withLock { $0.peak }
    }
  }

  @Test(.timeLimit(.minutes(30)), arguments: 14...28) func tenTransfersThatMoveDataStayWithinTheBudget(_ shift: Int) async throws {
    let pieceLength = 1 << shift
    let length = Self.length(pieceLength: pieceLength)
    let transfers = 10
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    try FileManager.default.createDirectory(at: workspace.seedDirectory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: workspace.leechDirectory, withIntermediateDirectories: true)
    try #require(Sampler.now() != nil, "This system doesn't say how much memory the process has")

    // The seed's files take no room: they're all zeros, which the file system leaves out.
    var torrents: [Data] = []
    for index in 0..<transfers {
      let name = "Memory \(shift)-\(index).bin"
      let file = workspace.seedDirectory.appending(path: name)
      #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
      let handle = try FileHandle(forWritingTo: file)
      try handle.truncate(atOffset: UInt64(length))
      try handle.close()
      torrents.append(try Self.zeros(name, length: length, pieceLength: pieceLength))
    }

    var seedConfiguration = SessionConfiguration(downloadDirectory: workspace.seedDirectory)
    seedConfiguration.listenPort = UInt16.random(in: 40000...60000)
    seedConfiguration.dhtEnabled = false
    seedConfiguration.lpdEnabled = false
    seedConfiguration.encryption = .disabled
    seedConfiguration.maxActiveSeeds = transfers
    seedConfiguration.memory = MemorySettings(limit: Self.seedBudget, followsSystem: false)
    let seeder = TorrentSession(configuration: seedConfiguration, databaseURL: workspace.root.appending(path: "seed.sqlite"))
    defer { Task { await seeder.shutdown() } }
    await seeder.start()
    var ids: [TorrentID] = []
    for torrent in torrents { ids.append(try await seeder.add(torrentFile: torrent)) }
    for id in ids { _ = try await Self.wait(seeder, id, within: .seconds(600)) { $0.isComplete && $0.activity == .seeding } }

    var configuration = SessionConfiguration(downloadDirectory: workspace.leechDirectory)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.encryption = .disabled
    configuration.maxActiveDownloads = transfers
    configuration.memory = MemorySettings(limit: Self.budget, followsSystem: false)
    let leecher = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "leech.sqlite"))
    defer { Task { await leecher.shutdown() } }
    let destination = MemoryTests.Destination(need: 2 * Self.mb)
    leecher.setDestinations { _ in .ready(destination) { _ in false } }
    await leecher.start()
    let seed = PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort)

    // What the process has with both sessions running and the seed ready: the rest comes from the transfers.
    try await Task.sleep(for: .seconds(2))
    let baseline = try #require(Sampler.now())
    let sampler = Sampler()
    defer { Task { _ = await sampler.stop() } }
    sampler.start()
    let started = ContinuousClock.now
    for torrent in torrents { _ = try await leecher.add(torrentFile: torrent, options: DestinationTests.added()) }
    for id in ids { await leecher.addPeer(id, address: seed) }
    var finished = false
    let deadline = started + Self.patience
    while !finished, ContinuousClock.now < deadline {
      var complete = 0
      for id in ids {
        guard let snapshot = await leecher.details(for: id)?.snapshot else { continue }
        if snapshot.isComplete { complete += 1 }
        // One that the queue started again after it waited for memory may need the seed again.
        if snapshot.activity == .downloading, snapshot.downloadRate < 1 { await leecher.addPeer(id, address: seed) }
      }
      finished = complete == transfers && destination.arrived == transfers * length
      if !finished { try await Task.sleep(for: .milliseconds(200)) }
    }
    let peak = await sampler.stop()
    let seconds = Double((ContinuousClock.now - started).components.seconds)
    let budgetPeak = leecher.memoryBudget.usage.peak
    let allowed = baseline + UInt64(Self.budget) + UInt64(Self.seedBudget) + Self.fixedAmount
    MemoryRun.append(
      MemoryRun.Line(
        pieceLength: pieceLength, transfers: transfers, bytes: transfers * length, seconds: seconds, baseline: baseline, peak: peak, budgetPeak: budgetPeak,
        budget: leecher.memoryBudget.ceiling, allowed: allowed))

    #expect(finished, "\(destination.arrived) of \(transfers * length) bytes arrived within \(Self.patience)")
    // What the budget counted was never more than it may, and the system saw no more than that and the fixed amount.
    #expect(budgetPeak <= leecher.memoryBudget.ceiling)
    #expect(
      peak <= allowed,
      "Pieces of \(pieceLength / 1_024) KB: \((peak - min(peak, baseline)) >> 20) MB more than before, \(Self.budget >> 20) + \(Self.seedBudget >> 20) + \(Self.fixedAmount >> 20) MB allowed"
    )

    // Removing them gives everything back at once.
    await leecher.remove(ids, deleteData: true)
    #expect(leecher.memoryBudget.reserved == 0 && leecher.memoryBudget.usage.promised == UTPMemory.guaranteed)
    await leecher.shutdown()
    await seeder.shutdown()
  }

  private static func wait(_ session: TorrentSession, _ id: TorrentID, within limit: Duration, until condition: (TorrentSnapshot) -> Bool) async throws
    -> TorrentSnapshot
  {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
      if let snapshot = await session.details(for: id)?.snapshot, condition(snapshot) { return snapshot }
      try await Task.sleep(for: .milliseconds(200))
    }
    let activity = await session.details(for: id)?.snapshot.activity
    Issue.record("Never happened for \(id): \(String(describing: activity))")
    throw CancellationError()
  }
}
