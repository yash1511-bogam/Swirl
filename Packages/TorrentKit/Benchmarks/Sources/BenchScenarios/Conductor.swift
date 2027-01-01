import BenchKit
import BenchSwarm
import Darwin
import Foundation
import Synchronization
import TorrentEngine

public struct ConductorOptions: Sendable {
  public var size: Size = .full
  public var repetitions = 3
  public var scenarios: [ScenarioName] = ScenarioName.allCases
  public var micro = true
  /// Other clients to compare with: "qbittorrent", "transmission".
  public var others: [String] = []
  /// The lines the comparison runs on. Nil stands for this Mac's loopback as fast as it goes.
  public var lines: [LineProfile?] = [LineProfile.named("1gbit")]
  public var checkData: ContentGenerator.Kind = .zeros
  /// `swirl-bench` itself, which is also the engine's process, the simulated peers' and the one that makes libraries.
  public var executable: URL
  public var workspace: Workspace
  public var commit: String
  public var label: String?
  public var qbittorrent: URL?
  public var transmission: URL?
  /// For the web download beside aria2: `aria2c`, or nil to look for it in the PATH and where Homebrew puts it.
  public var aria2: URL?
  public var sampleInterval = 0.2
  /// Results of other measurements to add, such as `swirl-internals`.
  public var includes: [URL] = []
  /// Where the logs of runs that failed are kept.
  public var logs: URL?
  public var keepRuns = false

  public init(executable: URL, workspace: Workspace, commit: String) {
    self.executable = executable
    self.workspace = workspace
    self.commit = commit
  }
}

/// Runs every scenario in processes of its own, measures them from outside, and puts the numbers together.
public struct Conductor: Sendable {
  public let options: ConductorOptions
  let say: @Sendable (String) -> Void
  /// Libraries depend on the engine that made them, so they're made again for every commit.
  static let cacheVersion = 1

  public init(options: ConductorOptions, say: @escaping @Sendable (String) -> Void) {
    self.options = options
    self.say = say
  }

  public func run() async -> BenchResults {
    let machine = MachineInfo.current(label: options.label)
    let engine = EngineSettings().configuration(downloads: URL(filePath: "/downloads"))
    let settings = BenchSettings(
      size: options.size.rawValue, repetitions: options.repetitions,
      scenarios: options.scenarios.map(\.rawValue) + (options.micro ? ["micro"] : []), clients: ["swirl"] + options.others,
      line: options.lines.map { $0?.name ?? "unlimited" }.joined(separator: ","), checkData: options.checkData.rawValue,
      engine: (try? JSONEncoder().encode(engine)).map { String(decoding: $0, as: UTF8.self) })
    var results = BenchResults(machine: machine, build: BuildInfo(commit: options.commit, configuration: "release"), settings: settings)
    var loads = [0.0, 0.0, 0.0]
    if getloadavg(&loads, 3) == 3, loads[0] > Double(machine.performanceCores) / 2 {
      say(String(format: "The Mac is busy (load %.1f): the numbers will vary more than they should.", loads[0]))
    }

    for repetition in 1...max(options.repetitions, 1) {
      for name in options.scenarios {
        let scenario = Catalog.make(name, options: ScenarioOptions(size: options.size, checkData: options.checkData))
        say("\(scenario.name.title)\(scenario.variant.isEmpty ? "" : " (\(scenario.variant))"), run \(repetition) of \(options.repetitions)")
        let run = await measure(scenario, repetition: repetition)
        report(run)
        results.runs.append(run)
      }
    }

    let others = options.others.compactMap(client)
    if !options.others.isEmpty {
      var infos: [String: ClientInfo] = [:]
      for repetition in 1...max(options.repetitions, 1) {
        for name in options.scenarios where name.isComparable {
          for line in options.lines {
            let scenario = Catalog.make(name, options: ScenarioOptions(size: options.size, line: line, viaTracker: true))
            say("\(scenario.name.title) (\(scenario.variant)) for the comparison, run \(repetition)")
            let swirl = await measure(scenario, repetition: repetition)
            report(swirl)
            results.runs.append(swirl)
            for other in others {
              let run = await measure(other, scenario, repetition: repetition, infos: &infos)
              report(run)
              results.runs.append(run)
            }
            for missing in options.others where !others.contains(where: { $0.name == missing }) {
              results.runs.append(
                BenchRun(scenario: name.rawValue, client: missing, variant: scenario.variant, repetition: repetition, failure: "\(missing) isn't installed"))
            }
          }
        }
      }
      results.clients = infos.values.sorted { $0.name < $1.name }
    }

    if options.micro {
      say("Small measurements")
      results.runs += await micro()
      // What other measurements found, such as the engine's internals, belongs with these.
      for include in options.includes {
        do {
          results.runs += try BenchResults.load(from: include).runs
        } catch {
          results.runs.append(BenchRun(scenario: "micro.internal", failure: "\(include.lastPathComponent): \(error)"))
        }
      }
    }
    return results
  }

  private func report(_ run: BenchRun) {
    if let failure = run.failure {
      say("  didn't finish: \(failure)")
      return
    }
    for metric in run.metrics where ["speed", "duration", "cpuPerGB", "memoryPeak", "cpuPercent", "timeToOpen", "timeToPlayback"].contains(metric.name) {
      say("  \(metric.name) \(Report.format(metric.value, unit: metric.unit))")
    }
  }

  // MARK: Swirl

  func measure(_ scenario: Scenario, repetition: Int) async -> BenchRun {
    // Those that compare two sides run them in Comparisons.swift.
    if !scenario.transports.isEmpty { return await measureTransports(scenario, repetition: repetition) }
    if scenario.role == .web { return await measureWeb(scenario, repetition: repetition) }
    var run = BenchRun(scenario: scenario.name.rawValue, variant: scenario.variant, repetition: repetition)
    run.targets = scenario.targets.isEmpty ? nil : scenario.targets
    let folder: URL
    do { folder = try options.workspace.runFolder(scenario.name.rawValue) } catch {
      run.failure = String(describing: error)
      return run
    }
    let children = Children()
    do {
      try options.workspace.requireSpace(scenario.space, for: scenario.name.title)
      let store = FixtureStore(workspace: options.workspace)
      var torrent: URL?
      if let fixture = scenario.fixture { torrent = try await store.torrent(fixture) }
      let library = folder.appending(path: "library", directoryHint: .isDirectory)
      if let kind = scenario.library { try Workspace.copy(try await prepare(kind), to: library) }
      let log = RunLog()
      var ports: [UInt16] = []
      var tracker: String?
      if !scenario.peers.isEmpty, let fixture = scenario.fixture, let torrent {
        let plan = SwarmPlan(fixture: fixture, torrent: torrent.path, peers: scenario.peers, line: scenario.line, tracker: scenario.viaTracker, verify: scenario.verify)
        children.add(try startSwarm(plan, in: folder, log: log))
        let ready = try await log.ready(timeout: 120)
        ports = ready.ports ?? []
        tracker = ready.values?["trackerPort"].map { "http://127.0.0.1:\(Int($0))/announce" }
      }
      var plan = SubjectPlan(
        role: scenario.role, database: library.appending(path: "Library.sqlite").path, downloads: folder.appending(path: "downloads").path,
        timeout: scenario.timeout)
      if [.download, .cloud, .playback].contains(scenario.role), let torrent { plan.torrents = [torrent.path] }
      if scenario.viaTracker { plan.trackers = tracker.map { [$0] } ?? [] } else { plan.peers = ports }
      plan.engine = scenario.engine
      plan.expected = scenario.expected
      plan.cloudRate = scenario.cloudRate
      let planFile = folder.appending(path: "subject.json")
      try PlanFile.write(plan, to: planFile)
      let subject = try ChildProcess(
        "subject", executable: options.executable, arguments: ["subject", "--plan", planFile.path], log: folder.appending(path: "subject.log"),
        readsInput: true)
      children.add(subject)
      follow(subject, into: log, isSubject: true)
      let sampler = ProcessSampler(pid: subject.pid, interval: options.sampleInterval)
      sampler.start()
      var record = RunRecord()
      do {
        try await follow(scenario, pid: subject.pid, log: log, record: &record)
      } catch {
        sampler.stop()
        throw error
      }
      record.last = ProcessCounters.read(subject.pid)
      subject.send("stop")
      _ = try? await log.mark("stopped", timeout: 120)
      await subject.waitForExit(timeout: 30)
      record.samples = sampler.stop()
      record.marks = await log.marks
      await children.stopAll()
      record.swarm = await log.latest
      let (metrics, notes) = Metrics.compute(scenario, record)
      run.metrics = metrics
      run.notes += notes
      if metrics.isEmpty { run.failure = "Nothing could be measured" }
    } catch {
      run.failure = String(describing: error)
      await children.stopAll()
    }
    finish(folder, failed: run.failure != nil, name: "\(scenario.name.rawValue)-\(repetition)")
    return run
  }

  /// Waits for what the scenario is about, and measures windows and settling from outside.
  private func follow(_ scenario: Scenario, pid: pid_t, log: RunLog, record: inout RunRecord) async throws {
    let patience = scenario.timeout + 60
    switch scenario.role {
    case .download, .cloud:
      _ = try await log.mark("added", timeout: 300)
      _ = try await log.mark("completed", timeout: patience)
      // The simulated peers count twice a second: a short download can be done before they said when its first block went.
      record.firstBlock = try await log.firstBlock(timeout: 10)
      try await settle(scenario, &record)
    case .seed:
      _ = try await log.mark("added", timeout: patience)
      record.firstBlock = try await log.firstBlock(timeout: 120)
      try await window(scenario, pid: pid, log: log, record: &record)
    case .idle:
      _ = try await log.mark("opened", timeout: patience)
      try await window(scenario, pid: pid, log: log, record: &record)
    case .playback:
      _ = try await log.mark("added", timeout: 300)
      let text = try await log.streamAddress(timeout: 120)
      guard let address = URL(string: text), let player = scenario.player, let size = scenario.fixture?.totalSize else {
        throw RunLog.Failed(description: "No address to play from")
      }
      let result = await onThread { Player.play(address, size: size, plan: player) }
      record.player = result
      if let problem = result.problem { throw RunLog.Failed(description: "The player: \(problem)") }
      try await settle(scenario, &record)
    case .check:
      _ = try await log.mark("checked", timeout: patience)
      try await settle(scenario, &record)
    case .open:
      _ = try await log.mark("opened", timeout: patience)
      try await settle(scenario, &record)
    case .prepare:
      break
    // Comparisons.swift measures these.
    case .web:
      break
    }
  }

  private func settle(_ scenario: Scenario, _ record: inout RunRecord) async throws {
    record.settleStart = Monotonic.now
    try await Task.sleep(for: .seconds(scenario.settle))
    record.settleEnd = Monotonic.now
  }

  /// A steady state, measured over a window after a while to warm up. The bytes in it are what the simulated peers counted.
  private func window(_ scenario: Scenario, pid: pid_t, log: RunLog, record: inout RunRecord) async throws {
    try await Task.sleep(for: .seconds(scenario.warmUp))
    guard let start = ProcessCounters.read(pid) else { throw RunLog.Failed(description: "The engine's process is gone") }
    try await Task.sleep(for: .seconds(scenario.window))
    guard let end = ProcessCounters.read(pid) else { throw RunLog.Failed(description: "The engine's process is gone") }
    record.windowStart = start
    record.windowEnd = end
    if !scenario.peers.isEmpty {
      // The simulated peers count twice a second: their next count closes the window.
      try await Task.sleep(for: .milliseconds(700))
      let received = scenario.peers.contains { $0.role == .leecher }
      record.windowBytes = await log.swarmBytes(at: end.time, received: received) - log.swarmBytes(at: start.time, received: received)
    }
  }

  private func startSwarm(_ plan: SwarmPlan, in folder: URL, log: RunLog) throws -> ChildProcess {
    let file = folder.appending(path: "swarm.json")
    try PlanFile.write(plan, to: file)
    let swarm = try ChildProcess(
      "swarm", executable: options.executable, arguments: ["swarm", "--plan", file.path], log: folder.appending(path: "swarm.log"), readsInput: true)
    follow(swarm, into: log, isSubject: false)
    return swarm
  }

  func follow(_ child: ChildProcess, into log: RunLog, isSubject: Bool) {
    Task.detached {
      for await line in child.lines {
        if isSubject { await log.subjectSaid(line) } else { await log.swarmSaid(line) }
      }
      if isSubject { await log.subjectHasEnded() } else { await log.swarmHasEnded() }
    }
  }

  /// A library made once for this commit by a process of its own, ready to be copied for a run.
  func prepare(_ kind: LibraryKind) async throws -> URL {
    struct Key: Encodable {
      var version: Int
      var commit: String
      var kind: LibraryKind
    }
    let folder = options.workspace.cache.appending(
      path: "libraries/\(Workspace.key(Key(version: Self.cacheVersion, commit: options.commit, kind: kind)))", directoryHint: .isDirectory)
    let library = folder.appending(path: "library", directoryHint: .isDirectory)
    if Workspace.isComplete(folder) { return library }
    Workspace.remove(folder)
    switch kind {
    case .seed(let spec): try options.workspace.requireSpace(spec.totalSize, for: "Making the library for \(kind.name)")
    case .check(let spec) where spec.content == .random: try options.workspace.requireSpace(spec.totalSize, for: "Making the library for \(kind.name)")
    default: break
    }
    say("  making the library of \(kind.name), once")
    var plan = SubjectPlan(
      role: .prepare, database: library.appending(path: "Library.sqlite").path, downloads: folder.appending(path: "data").path, timeout: 7_200)
    plan.library = kind
    plan.workspace = options.workspace.root.path
    let file = folder.appending(path: "prepare.json")
    try PlanFile.write(plan, to: file)
    let log = RunLog()
    let child = try ChildProcess(
      "prepare", executable: options.executable, arguments: ["subject", "--plan", file.path], log: folder.appending(path: "prepare.log"))
    follow(child, into: log, isSubject: true)
    do {
      _ = try await log.mark("prepared", timeout: 7_200)
    } catch {
      await child.stop()
      throw error
    }
    await child.waitForExit(timeout: 60)
    try Workspace.markComplete(folder)
    return library
  }

  /// The run's folder goes, except for the logs of one that failed.
  func finish(_ folder: URL, failed: Bool, name: String) {
    if failed, let logs = options.logs {
      let target = logs.appending(path: name, directoryHint: .isDirectory)
      try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
      let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
      for file in files where ["log", "json"].contains(file.pathExtension) {
        try? FileManager.default.copyItem(at: file, to: target.appending(path: file.lastPathComponent))
      }
    }
    if !options.keepRuns { Workspace.remove(folder) }
  }

  // MARK: Small measurements

  private func micro() async -> [BenchRun] {
    let file = options.workspace.runs.appending(path: "micro-\(UUID().uuidString.prefix(8)).json")
    defer { Workspace.remove(file) }
    do {
      let child = try ChildProcess(
        "micro", executable: options.executable, arguments: ["micro", "--output", file.path, "--commit", options.commit],
        log: options.workspace.runs.appending(path: "micro.log"), readsOutput: false)
      guard await child.waitForExit(timeout: 3_600) == 0 else {
        await child.stop()
        return [BenchRun(scenario: "micro", failure: "The small measurements didn't finish")]
      }
      return try BenchResults.load(from: file).runs
    } catch {
      return [BenchRun(scenario: "micro", failure: String(describing: error))]
    }
  }

  // MARK: Other clients

  private func client(_ name: String) -> (any OtherClient)? {
    switch name {
    case "qbittorrent":
      let found = options.qbittorrent ?? Self.program("qbittorrent-nox") ?? Self.existing("/Applications/qBittorrent.app/Contents/MacOS/qbittorrent")
      return found.map { QBittorrentClient(executable: $0) }
    case "transmission":
      return (options.transmission ?? Self.program("transmission-daemon")).map { TransmissionClient(executable: $0) }
    default:
      return nil
    }
  }

  /// A program in the PATH, or where Homebrew puts them.
  public static func program(_ name: String) -> URL? {
    let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
    for path in paths {
      if let url = existing(URL(filePath: path).appending(path: name).path) { return url }
    }
    return nil
  }

  static func existing(_ path: String) -> URL? { FileManager.default.isExecutableFile(atPath: path) ? URL(filePath: path) : nil }

  private func measure(_ other: any OtherClient, _ scenario: Scenario, repetition: Int, infos: inout [String: ClientInfo]) async -> BenchRun {
    var run = BenchRun(scenario: scenario.name.rawValue, client: other.name, variant: scenario.variant, repetition: repetition)
    let folder: URL
    do { folder = try options.workspace.runFolder("\(scenario.name.rawValue)-\(other.name)") } catch {
      run.failure = String(describing: error)
      return run
    }
    let children = Children()
    do {
      guard let fixture = scenario.fixture, [.download, .seed].contains(scenario.role) else {
        throw RunLog.Failed(description: "\(other.name) can't run this scenario")
      }
      try options.workspace.requireSpace(scenario.space, for: scenario.name.title)
      let store = FixtureStore(workspace: options.workspace)
      let torrent = try await store.torrent(fixture)
      let log = RunLog()
      let swarmPlan = SwarmPlan(fixture: fixture, torrent: torrent.path, peers: scenario.peers, line: scenario.line, tracker: true, verify: scenario.verify)
      children.add(try startSwarm(swarmPlan, in: folder, log: log))
      let ready = try await log.ready(timeout: 120)
      guard let port = ready.values?["trackerPort"] else { throw RunLog.Failed(description: "The simulated peers have no tracker") }
      let data = try FixtureBuilder.adding(tracker: "http://127.0.0.1:\(Int(port))/announce", to: try Data(contentsOf: torrent))
      let limits = ClientLimits(
        connections: scenario.engine.maxConnections ?? 400, connectionsPerTorrent: scenario.engine.maxConnectionsPerTorrent ?? 80)
      let profile = folder.appending(path: other.name, directoryHint: .isDirectory)
      let process = try await other.start(in: profile, peerPort: try freePort(), limits: limits)
      children.add(process)
      if infos[other.name] == nil { infos[other.name] = try? await other.describe() }
      let sampler = ProcessSampler(pid: process.pid, interval: options.sampleInterval)
      sampler.start()
      let parsed = try Fixture(spec: fixture, torrent: data)
      let hash = (parsed.info.infoHashes.v1 ?? parsed.infoHash).hexString
      let isSeeding = scenario.role == .seed
      let saveTo = try isSeeding ? store.materialized(fixture) : profile.appending(path: "downloads")
      var record = RunRecord()
      record.marks["added"] = ChildEvent(.mark, name: "added", counters: ProcessCounters.read(process.pid))
      do {
        try await other.add(data, hash: hash, saveTo: saveTo, isSeeding: isSeeding)
        if isSeeding {
          record.firstBlock = try await log.firstBlock(timeout: 600)
          try await window(scenario, pid: process.pid, log: log, record: &record)
        } else {
          // It's asked ten times a second: within a tenth of a second of when it says it's done.
          let deadline = Monotonic.now + UInt64(scenario.timeout * 1e9)
          while true {
            let status = try await other.status(hash)
            if let problem = status.problem { throw RunLog.Failed(description: problem) }
            if status.isComplete { break }
            guard Monotonic.now < deadline, process.isRunning else {
              throw RunLog.Failed(description: "\(other.name) didn't finish within \(Int(scenario.timeout)) seconds (\(Int(status.progress * 100)) %)")
            }
            try await Task.sleep(for: .milliseconds(100))
          }
          record.marks["completed"] = ChildEvent(
            .mark, name: "completed", counters: ProcessCounters.read(process.pid), values: ["bytes": Double(fixture.totalSize)])
          record.firstBlock = try await log.firstBlock(timeout: 10)
          try await settle(scenario, &record)
        }
      } catch {
        sampler.stop()
        throw error
      }
      record.last = ProcessCounters.read(process.pid)
      record.samples = sampler.stop()
      await other.shutdown()
      await children.stopAll()
      record.swarm = await log.latest
      let (metrics, notes) = Metrics.compute(scenario, record, client: other.name)
      run.metrics = metrics
      run.notes += notes
      if metrics.isEmpty { run.failure = "Nothing could be measured" }
    } catch {
      run.failure = String(describing: error)
      await other.shutdown()
      await children.stopAll()
    }
    finish(folder, failed: run.failure != nil, name: "\(scenario.name.rawValue)-\(other.name)-\(repetition)")
    return run
  }
}

/// The processes of one run, to end them all, the engine's first.
final class Children: Sendable {
  private let list = Mutex<[ChildProcess]>([])

  func add(_ child: ChildProcess) { list.withLock { $0.append(child) } }

  func stopAll() async {
    for child in list.withLock({ $0 }).reversed() { await child.stop(grace: 10) }
  }
}

/// Runs blocking work on a thread of its own, so that the cooperative pool isn't held up by it.
func onThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
  await withCheckedContinuation { continuation in
    let thread = Thread { continuation.resume(returning: body()) }
    thread.name = "Swirl.blocking"
    thread.start()
  }
}
