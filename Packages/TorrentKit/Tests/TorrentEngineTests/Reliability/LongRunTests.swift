import Foundation
import Testing
@testable import TorrentEngine

/// How long the long runs go, from the environment, so that ordinary test runs stay quick. `SWIRL_LONG_RUN` is the
/// number of seconds, such as 259200 for three days, or 1 for five minutes; without it they don't run. `SWIRL_LONG_RUN_SEED`
/// repeats a run exactly as it went, and `SWIRL_LONG_RUN_REPORT` is where its summary goes as JSON. With xcodebuild their
/// names begin with `TEST_RUNNER_`.
enum LongRun {
  static var environment: [String: String] { ProcessInfo.processInfo.environment }

  static var seconds: Double? {
    guard let text = environment["SWIRL_LONG_RUN"]?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text != "0" else { return nil }
    guard text != "1", let value = Double(text), value.isFinite else { return 300 }
    return min(max(value, 30), 7 * 24 * 3600)
  }

  static var isRequested: Bool { seconds != nil }

  static var seed: UInt64 { environment["SWIRL_LONG_RUN_SEED"].flatMap { UInt64($0) } ?? UInt64(Date().timeIntervalSince1970) }

  static var report: URL? { environment["SWIRL_LONG_RUN_REPORT"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) } }
}

/// Random numbers that are the same for the same seed (SplitMix64), so that a run that failed can be repeated.
struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64

  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

/// What the run found, as the nightly workflow keeps it for a week.
struct LongRunReport: Codable {
  struct Sample: Codable {
    var second: Double
    var resident: UInt64?
    var footprint: UInt64?
    var threads: Int?
    var openFiles: Int?
    var budget: Int
  }

  var seed: UInt64
  var seconds: Double
  var started: Date
  var actions: [String: Int] = [:]
  var samples: [Sample] = []
  var problems: [String] = []
  var passed = false
}

/// Days of adding, removing, pausing, restarts, network changes and peers that come and go, chosen at random from a seed
///. Through all of it the memory budget holds, honest peers are never blamed for bad data, and afterwards the process
/// has no more threads, open files or memory than early on. Runs only with `SWIRL_LONG_RUN`.
@Suite("Long runs", .serialized, .enabled(if: LongRun.isRequested, "Set SWIRL_LONG_RUN to the seconds it should run"))
struct LongRunTests {
  /// A piece of content for the swarm, made from the seed.
  struct Item {
    var name: String
    var torrent: Data
    var id: TorrentID
  }

  static func makeItems(in folder: URL, count: Int, using random: inout SeededGenerator) throws -> [Item] {
    let formats: [TorrentCreator.Format] = [.v1, .v2, .hybrid]
    var items: [Item] = []
    for index in 0..<count {
      let content = folder.appending(path: "Item \(index)", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
      for file in 0..<Int.random(in: 1...4, using: &random) {
        var bytes = [UInt8](repeating: 0, count: Int.random(in: 20_000...700_000, using: &random))
        for position in bytes.indices { bytes[position] = UInt8.random(in: 0...255, using: &random) }
        try Data(bytes).write(to: content.appending(path: "part \(file).bin"))
      }
      var options = TorrentCreator.Options()
      options.format = formats[index % formats.count]
      options.pieceLength = [16, 32, 64][index % 3] * 1024
      let torrent = try TorrentCreator().create(from: content, options: options)
      items.append(Item(name: "Item \(index)", torrent: torrent, id: try Metainfo(data: torrent).info.infoHashes.id))
    }
    return items
  }

  static func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    return sorted[sorted.count / 2]
  }

  @Test func daysOfChangesLeakNothing() async throws {
    let seconds = try #require(LongRun.seconds)
    let seed = LongRun.seed
    var random = SeededGenerator(seed: seed)
    var report = LongRunReport(seed: seed, seconds: seconds, started: Date())
    let seedSide = LoopbackTransferTests.Workspace(), otherSide = LoopbackTransferTests.Workspace(), side = LoopbackTransferTests.Workspace()
    defer {
      seedSide.cleanup()
      otherSide.cleanup()
      side.cleanup()
    }
    let items = try Self.makeItems(in: seedSide.seedDirectory, count: 6, using: &random)
    let seeder = seedSide.session("seed", directory: seedSide.seedDirectory, encryption: .prefer)
    defer { Task { await seeder.shutdown() } }
    await seeder.start()
    for item in items { _ = try await seeder.add(torrentFile: item.torrent) }
    for item in items { try await LoopbackTransferTests.waitForCompletion(seeder, id: item.id) }
    // A second peer with half of them, which comes and goes.
    try FileManager.default.createDirectory(at: otherSide.seedDirectory, withIntermediateDirectories: true)
    for item in items.prefix(3) {
      try FileManager.default.copyItem(at: seedSide.seedDirectory.appending(path: item.name), to: otherSide.seedDirectory.appending(path: item.name))
    }
    var other: TorrentSession?
    defer { Task { [other] in await other?.shutdown() } }

    var leech = side.session("leech", directory: side.leechDirectory, encryption: .prefer)
    defer { Task { [leech] in await leech.shutdown() } }
    await leech.start()
    var added: Set<TorrentID> = []
    let start = ContinuousClock.now
    let deadline = start + .seconds(seconds)
    var lastSample = start - .seconds(10), lastCheck = start
    var online = NetworkState()
    online.outgoing = [.ipv4: "192.0.2.10"]
    var isOffline = false

    func connect(_ session: TorrentSession, _ id: TorrentID) async {
      await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
      if let other { await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await other.listeningPort)) }
    }
    func sample() {
      let now = ContinuousClock.now
      let resources = ProcessResources.current()
      report.samples.append(
        LongRunReport.Sample(
          second: Double((now - start).components.seconds), resident: resources.resident, footprint: resources.footprint, threads: resources.threads,
          openFiles: resources.openFiles, budget: leech.memoryBudget.usage.reserved))
      // At most a few thousand, evenly: every other one goes when there are too many.
      if report.samples.count > 4000 { report.samples = report.samples.enumerated().filter { $0.offset % 2 == 0 }.map(\.element) }
    }

    while ContinuousClock.now < deadline {
      let roll = Int.random(in: 0..<100, using: &random)
      let pick = items[Int.random(in: 0..<items.count, using: &random)]
      let action: String
      switch roll {
      case 0..<18:
        action = "add"
        if !added.contains(pick.id) {
          var options = AddTorrentOptions()
          options.sequential = Bool.random(using: &random)
          _ = try? await leech.add(torrentFile: pick.torrent, options: options)
          added.insert(pick.id)
          await connect(leech, pick.id)
        }
      case 18..<28:
        action = "remove"
        if added.contains(pick.id) {
          await leech.remove([pick.id], deleteData: Bool.random(using: &random))
          added.remove(pick.id)
        }
      case 28..<38:
        action = "pause"
        await leech.pause([pick.id])
      case 38..<50:
        action = "resume"
        await leech.resume([pick.id])
      case 50..<56:
        action = isOffline ? "network back" : "network gone"
        var offline = NetworkState()
        offline.isAvailable = false
        await leech.networkChanged(NetworkChange(cause: .device, old: isOffline ? offline : online, new: isOffline ? online : offline))
        isOffline.toggle()
      case 56..<60:
        action = "network moved"
        if !isOffline {
          var moved = online
          moved.outgoing = [.ipv4: "192.0.2.\(Int.random(in: 11...250, using: &random))"]
          await leech.networkChanged(NetworkChange(cause: .device, old: online, new: moved))
          online = moved
        }
      case 60..<63:
        action = "recheck"
        await leech.recheck([pick.id])
      case 63..<68:
        action = "settings"
        var configuration = await leech.configuration
        configuration.maxConnections = Int.random(in: 20...400, using: &random)
        configuration.downloadLimit = Bool.random(using: &random) ? nil : Int.random(in: 50_000...2_000_000, using: &random)
        configuration.encryption = [EncryptionMode.prefer, .require, .disabled][Int.random(in: 0..<3, using: &random)]
        await leech.updateConfiguration(configuration)
      case 68..<71:
        action = "restart"
        await leech.shutdown()
        leech = side.session("leech", directory: side.leechDirectory, encryption: .prefer)
        await leech.start()
        for id in added { await connect(leech, id) }
      case 71..<76:
        action = other == nil ? "peer comes" : "peer goes"
        if let session = other {
          await session.shutdown()
          other = nil
        } else {
          let session = otherSide.session("other", directory: otherSide.seedDirectory, encryption: .prefer)
          await session.start()
          for item in items.prefix(3) { _ = try? await session.add(torrentFile: item.torrent) }
          other = session
          for id in added { await leech.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await session.listeningPort)) }
        }
      default:
        action = "wait"
        try await Task.sleep(for: .milliseconds(Int.random(in: 200...2000, using: &random)))
      }
      report.actions[action, default: 0] += 1

      let now = ContinuousClock.now
      if now - lastSample >= .seconds(2) {
        lastSample = now
        sample()
        let usage = leech.memoryBudget.usage
        if usage.reserved > usage.limit { report.problems.append("The memory budget was exceeded: \(usage.reserved) of \(usage.limit)") }
      }
      if now - lastCheck >= .seconds(30) {
        lastCheck = now
        for id in added {
          if let failures = await leech.details(for: id)?.hashFailures, failures > 0 { report.problems.append("Honest peers were blamed for bad data in \(id.rawValue.prefix(8))") }
        }
      }
    }

    // Everything goes, and then nothing may be left of it.
    if isOffline {
      var offline = NetworkState()
      offline.isAvailable = false
      await leech.networkChanged(NetworkChange(cause: .device, old: offline, new: online))
    }
    await leech.remove(Array(added), deleteData: true)
    await leech.shutdown()
    await other?.shutdown()
    await seeder.shutdown()
    try await Task.sleep(for: .seconds(3))
    sample()

    // Early on is after the first fifth, or the first minute for runs that are long enough.
    let warm = max(min(seconds / 5, 60), seconds / 10)
    let early = report.samples.filter { $0.second >= warm && $0.second < warm + max(seconds / 5, 30) }
    let late = report.samples.dropLast().suffix(max(report.samples.count / 5, 1))
    let final = try #require(report.samples.last)
    func values(_ samples: [LongRunReport.Sample], _ value: (LongRunReport.Sample) -> Double?) -> [Double] { samples.compactMap(value) }
    if let threads = Self.median(values(early) { $0.threads.map(Double.init) }), let now = final.threads, Double(now) > threads + 8 {
      report.problems.append("Threads grew from \(Int(threads)) to \(now)")
    }
    if let files = Self.median(values(early) { $0.openFiles.map(Double.init) }), let now = final.openFiles, Double(now) > files + 16 {
      report.problems.append("Open files grew from \(Int(files)) to \(now)")
    }
    if let before = Self.median(values(early) { $0.resident.map(Double.init) }), let after = Self.median(values(Array(late)) { $0.resident.map(Double.init) }),
      after > before + max(48 * 1_048_576, before / 4)
    {
      report.problems.append("Resident memory grew from \(Int(before / 1_048_576)) MB to \(Int(after / 1_048_576)) MB")
    }
    if final.budget > 0 { report.problems.append("\(final.budget) bytes of the memory budget were still taken at the end") }
    report.passed = report.problems.isEmpty
    if let url = LongRun.report {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      encoder.dateEncodingStrategy = .iso8601
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try encoder.encode(report).write(to: url)
    }
    for problem in report.problems { Issue.record("\(problem) (repeat with SWIRL_LONG_RUN_SEED=\(seed))") }
  }
}
