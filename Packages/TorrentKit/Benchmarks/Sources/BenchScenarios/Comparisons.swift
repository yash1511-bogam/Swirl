import BenchKit
import BenchSwarm
import Foundation
import TorrentEngine

/// The web server of a web download, and what happens on the way.
public struct WebScenario: Sendable, Hashable {
  public var size: Int64
  public var seed: UInt64
  /// For Swirl and for aria2 alike.
  public var connections: Int
  /// Bytes per second for each of the server's connections, or nil for as fast as the Mac goes.
  public var rate: Int?
  /// The share of the file after which the network changes, or nil if it doesn't.
  public var changeAt: Double?

  public init(size: Int64, seed: UInt64, connections: Int, rate: Int?, changeAt: Double?) {
    self.size = size
    self.seed = seed
    self.connections = connections
    self.rate = rate
    self.changeAt = changeAt
  }
}

/// What the engine's process downloads with DownloadKit, for the role `web`.
public struct WebPlan: Codable, Sendable, Hashable {
  public var url: String
  public var size: Int64
  /// In hexadecimal. DownloadKit checks the file against it, as against one that a person entered.
  public var sha256: String
  public var connections: Int
  /// Asking for it makes the server go quiet, as a network that's gone does to the connections that went over it.
  public var quietURL: String?
  public var changeAt: Double?

  public init(url: String, size: Int64, sha256: String, connections: Int, quietURL: String? = nil, changeAt: Double? = nil) {
    self.url = url
    self.size = size
    self.sha256 = sha256
    self.connections = connections
    self.quietURL = quietURL
    self.changeAt = changeAt
  }
}

/// The measurements that compare: uTP with TCP between two of Swirl's engines, and a web download with aria2's and
/// through a change of network. Each is one run with the numbers of both sides and the roadmap's target.
extension Conductor {
  // MARK: uTP beside TCP

  /// The same download, from a seeding engine in a process of its own, once with each kind of connection. The downloading
  /// engine is held to the scenario's line, the same for both.
  func measureTransports(_ scenario: Scenario, repetition: Int) async -> BenchRun {
    var run = BenchRun(scenario: scenario.name.rawValue, variant: scenario.variant, repetition: repetition)
    run.targets = scenario.targets
    do {
      guard let fixture = scenario.fixture, let kind = scenario.library else { throw RunLog.Failed(description: "Nothing to seed") }
      try options.workspace.requireSpace(scenario.space, for: scenario.name.title)
      let torrent = try await FixtureStore(workspace: options.workspace).torrent(fixture)
      let library = try await prepare(kind)
      var speeds: [PeerTransportSettings.Mode: Double] = [:]
      for mode in scenario.transports {
        let name = mode == .onlyUTP ? "UTP" : "TCP"
        let (speed, cpu) = try await download(scenario, torrent: torrent, seeding: library, mode: mode, repetition: repetition)
        speeds[mode] = speed
        run.metrics.append(.speed("speed\(name)", bytesPerSecond: speed))
        if let cpu { run.metrics.append(cpu) }
        say("  \(name) \(Report.format(speed, unit: "B/s"))")
      }
      if let tcp = speeds[.onlyTCP], let utp = speeds[.onlyUTP], tcp > 0 {
        run.metrics.append(.other("utpShare", utp / tcp * 100, unit: "%", better: .higher))
      }
    } catch {
      run.failure = String(describing: error)
    }
    return run
  }

  /// One download from a seeding engine that takes both kinds, by `mode` alone. Returns its speed, from adding it until the
  /// engine's own word that everything arrived, and the processor time it took for each gigabyte.
  private func download(_ scenario: Scenario, torrent: URL, seeding library: URL, mode: PeerTransportSettings.Mode, repetition: Int) async throws
    -> (Double, BenchMetric?)
  {
    let folder = try options.workspace.runFolder("\(scenario.name.rawValue)-\(mode.rawValue)")
    let children = Children()
    var failed = true
    defer { finish(folder, failed: failed, name: "\(scenario.name.rawValue)-\(mode.rawValue)-\(repetition)") }
    do {
      let seedLibrary = folder.appending(path: "seed", directoryHint: .isDirectory)
      try Workspace.copy(library, to: seedLibrary)
      var seedPlan = SubjectPlan(
        role: .seed, database: seedLibrary.appending(path: "Library.sqlite").path, downloads: folder.appending(path: "seed-downloads").path,
        timeout: scenario.timeout)
      seedPlan.expected = 1
      seedPlan.engine.transports = PeerTransportSettings.Mode.tcpAndUTP.rawValue
      let seedLog = RunLog()
      let seeder = try startSubject("seed", seedPlan, in: folder, log: seedLog)
      children.add(seeder)
      let started = try await seedLog.mark("started", timeout: 120)
      guard let value = started.values?["port"], let port = UInt16(exactly: value), port != 0 else {
        throw RunLog.Failed(description: "The seeding engine didn't say its port")
      }
      _ = try await seedLog.mark("added", timeout: scenario.timeout)

      var plan = SubjectPlan(
        role: .download, database: folder.appending(path: "library/Library.sqlite").path, downloads: folder.appending(path: "downloads").path,
        timeout: scenario.timeout)
      plan.torrents = [torrent.path]
      plan.peers = [port]
      plan.engine = scenario.engine
      plan.engine.transports = mode.rawValue
      let log = RunLog()
      let subject = try startSubject("subject", plan, in: folder, log: log)
      children.add(subject)
      let added = try await log.mark("added", timeout: 300)
      let completed = try await log.mark("completed", timeout: scenario.timeout + 60)
      subject.send("stop")
      _ = try? await log.mark("stopped", timeout: 60)
      await children.stopAll()
      let bytes = completed.values?["bytes"] ?? Double(scenario.fixture?.totalSize ?? 0)
      let seconds = Monotonic.seconds(from: added.time, to: completed.time)
      guard seconds > 0, bytes > 0 else { throw RunLog.Failed(description: "Nothing could be measured") }
      var cpu: BenchMetric?
      if let start = added.counters, let end = completed.counters {
        cpu = BenchMetric.cpuPerGB("cpuPerGB\(mode == .onlyUTP ? "UTP" : "TCP")", seconds: ProcessUse(from: start, to: end).cpu, bytes: bytes)
      }
      failed = false
      return (bytes / seconds, cpu)
    } catch {
      await children.stopAll()
      throw error
    }
  }

  /// Starts one of `swirl-bench`'s engine processes with its plan, and follows what it says.
  func startSubject(_ name: String, _ plan: SubjectPlan, in folder: URL, log: RunLog) throws -> ChildProcess {
    let file = folder.appending(path: "\(name).json")
    try PlanFile.write(plan, to: file)
    let child = try ChildProcess(
      name, executable: options.executable, arguments: ["subject", "--plan", file.path], log: folder.appending(path: "\(name).log"), readsInput: true)
    follow(child, into: log, isSubject: true)
    return child
  }

  // MARK: Web downloads

  /// A web download with DownloadKit in the engine's process, from a server on this Mac. With `changeAt`, the network
  /// changes on the way, and the number is how long it took to go on. Without it, aria2 downloads the same file from the same
  /// server with as many connections, and the number is how fast Swirl was beside it.
  func measureWeb(_ scenario: Scenario, repetition: Int) async -> BenchRun {
    var run = BenchRun(scenario: scenario.name.rawValue, variant: scenario.variant, repetition: repetition)
    run.targets = scenario.targets
    guard let web = scenario.web else {
      run.failure = "Nothing to download"
      return run
    }
    let folder: URL
    do { folder = try options.workspace.runFolder(scenario.name.rawValue) } catch {
      run.failure = String(describing: error)
      return run
    }
    let children = Children()
    var server: WebServer?
    do {
      try options.workspace.requireSpace(scenario.space, for: scenario.name.title)
      let made = try WebServer(size: web.size, seed: web.seed, rate: web.rate)
      server = made
      let digest = await onThread { made.sha256() }
      var plan = SubjectPlan(
        role: .web, database: folder.appending(path: "web/Library.sqlite").path, downloads: folder.appending(path: "downloads").path,
        timeout: scenario.timeout)
      plan.web = WebPlan(
        url: made.url.absoluteString, size: web.size, sha256: digest, connections: web.connections,
        quietURL: web.changeAt == nil ? nil : made.quietURL.absoluteString, changeAt: web.changeAt)
      let log = RunLog()
      let subject = try startSubject("subject", plan, in: folder, log: log)
      children.add(subject)
      let sampler = ProcessSampler(pid: subject.pid, interval: options.sampleInterval)
      sampler.start()
      let added: ChildEvent, received: ChildEvent, completed: ChildEvent
      do {
        added = try await log.mark("added", timeout: 120)
        received = try await log.mark("received", timeout: scenario.timeout)
        // The check against the file's SHA-256 comes after the bytes, and isn't part of the speed.
        completed = try await log.mark("completed", timeout: 600)
      } catch {
        _ = sampler.stop()
        throw error
      }
      subject.send("stop")
      _ = try? await log.mark("stopped", timeout: 60)
      await subject.waitForExit(timeout: 30)
      let samples = sampler.stop()
      let seconds = Monotonic.seconds(from: added.time, to: received.time)
      guard seconds > 0 else { throw RunLog.Failed(description: "Nothing could be measured") }
      let speed = Double(web.size) / seconds
      run.metrics.append(.speed("speed", bytesPerSecond: speed))
      run.metrics.append(.time("duration", seconds: seconds))
      run.metrics.append(.time("checkDuration", seconds: Monotonic.seconds(from: received.time, to: completed.time)))
      if let start = added.counters, let end = received.counters, let cpu = BenchMetric.cpuPerGB(seconds: ProcessUse(from: start, to: end).cpu, bytes: Double(web.size)) {
        run.metrics.append(cpu)
      }
      if let peak = samples.map(\.footprint).max(), peak > 0 { run.metrics.append(.memory("memoryPeak", bytes: Double(peak))) }
      run.metrics.append(.other("requests", Double(made.counts.requests), unit: "requests"))
      if web.changeAt != nil {
        if let cost = made.recoveryTime() {
          // It goes by the download's own ticks of a second, so it varies more than 5 % from run to run: the target judges it.
          run.metrics.append(BenchMetric("networkChangeCost", cost, unit: "s", kind: .other, better: .lower))
        } else {
          run.notes.append("After the change of network, the download never got back to half its speed before it ended.")
        }
      } else if let aria2 = options.aria2 ?? Conductor.program("aria2c") {
        let theirs = try await aria2Download(aria2, from: made, connections: web.connections, in: folder, digest: digest, timeout: scenario.timeout)
        run.metrics.append(.other("aria2Speed", theirs.speed, unit: "B/s", better: .higher))
        run.metrics.append(.other("shareOfAria2", speed / theirs.speed * 100, unit: "%", better: .higher))
        run.notes.append("\(theirs.version), with --split and --max-connection-per-server of \(web.connections), on the same server.")
        say("  aria2 \(Report.format(theirs.speed, unit: "B/s")), Swirl \(Report.format(speed, unit: "B/s"))")
      } else {
        run.notes.append("aria2 isn't installed (brew install aria2, or --aria2 PATH), so there's nothing to compare with.")
      }
    } catch {
      run.failure = String(describing: error)
    }
    server?.close()
    await children.stopAll()
    finish(folder, failed: run.failure != nil, name: "\(scenario.name.rawValue)-\(repetition)")
    return run
  }

  /// aria2 downloads the server's file into the run's folder. Returns its speed, from its start until it ended with the whole
  /// file, which is checked as Swirl's is.
  private func aria2Download(_ program: URL, from server: WebServer, connections: Int, in folder: URL, digest: String, timeout: Double) async throws
    -> (speed: Double, version: String)
  {
    let version = (try? ChildProcess.output(of: program.path, ["--version"], timeout: 10))?.split(separator: "\n").first.map(String.init) ?? "aria2"
    let target = folder.appending(path: "aria2", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let arguments = [
      "--no-conf=true", "--dir=\(target.path)", "--out=file.bin", "--split=\(connections)", "--max-connection-per-server=\(connections)",
      "--min-split-size=1M", "--file-allocation=none", "--allow-overwrite=true", "--auto-file-renaming=false", "--summary-interval=0",
      "--console-log-level=warn", server.url.absoluteString,
    ]
    let started = Monotonic.now
    let child = try ChildProcess("aria2", executable: program, arguments: arguments, log: folder.appending(path: "aria2.log"), readsOutput: false)
    guard let status = await child.waitForExit(timeout: timeout) else {
      await child.stop()
      throw RunLog.Failed(description: "aria2 didn't finish within \(Int(timeout)) seconds")
    }
    let seconds = Monotonic.seconds(from: started, to: Monotonic.now)
    guard status == 0, seconds > 0 else { throw RunLog.Failed(description: "aria2 ended with \(status)") }
    let file = target.appending(path: "file.bin")
    guard await onThread({ WebServer.sha256(of: file) }) == digest else { throw RunLog.Failed(description: "aria2's file isn't the server's") }
    return (Double(server.size) / seconds, version)
  }
}
