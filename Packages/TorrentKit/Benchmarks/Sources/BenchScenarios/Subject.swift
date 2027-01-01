import BenchKit
import BenchSwarm
import Foundation
import Synchronization
import TorrentEngine

/// The process whose numbers count: Swirl's engine as the apps use it, through its public interface, and nothing else that
/// costs anything. It tells the conductor what happened when, and waits for "stop" on standard input.
public enum SubjectProcess {
  public struct Failure: Error, CustomStringConvertible {
    public var description: String
    init(_ description: String) { self.description = description }
  }

  public static func run(plan: SubjectPlan) async -> Int32 {
    let stop = StopSignal()
    stop.listenToStandardInput()
    do {
      try await perform(plan, stop: stop)
      return 0
    } catch {
      ChildEvent(.failed, counters: .current(), text: String(describing: error)).emit()
      return 1
    }
  }

  static func mark(_ name: String, _ values: [String: Double]? = nil) {
    ChildEvent(.mark, name: name, counters: .current(), values: values).emit()
  }

  private static func perform(_ plan: SubjectPlan, stop: StopSignal) async throws {
    let downloads = URL(filePath: plan.downloads)
    try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
    let configuration = plan.engine.configuration(downloads: downloads)
    if plan.role == .prepare {
      guard let library = plan.library, let workspace = plan.workspace else { throw Failure("Nothing to prepare") }
      return try await LibraryMaker.make(library, plan: plan, configuration: configuration, workspace: Workspace(root: URL(filePath: workspace)))
    }
    // A web download needs no torrent engine: SubjectWeb.swift.
    if plan.role == .web { return try await WebSubject.run(plan, stop: stop) }
    let session = TorrentSession(configuration: configuration, databaseURL: URL(filePath: plan.database))
    let cloud = SimulatedCloud(rate: plan.cloudRate)
    if plan.role == .cloud {
      session.setDestinations { _ in .ready(cloud, isTemporary: { _ in false }) }
    }
    let events = session.events
    await session.start()
    // Where it listens, for a conductor that connects another engine to this one.
    let port = await session.listeningPort
    mark("started", ["port": Double(port)])
    switch plan.role {
    case .download, .cloud:
      let ids = try await add(plan, to: session)
      mark("added")
      let bytes = await wantedBytes(ids, session)
      try await completion(of: ids, events: events, stop: stop, timeout: plan.timeout)
      var values = ["bytes": Double(bytes)]
      if plan.role == .cloud {
        let totals = cloud.totals
        values["arrived"] = Double(totals.bytes)
        values["files"] = Double(totals.files)
        if let first = totals.firstArrival { values["firstArrival"] = Double(first) }
        if !totals.problems.isEmpty { throw Failure(totals.problems.joined(separator: "; ")) }
      }
      mark("completed", values)
    case .playback:
      let ids = try await add(plan, to: session)
      mark("added")
      guard let id = ids.first, let url = await session.streamURL(for: id, file: 0) else { throw Failure("There's no address to play from") }
      ChildEvent(.stream, text: url.absoluteString).emit()
    case .seed:
      let ids = try await library(session, expected: plan.expected ?? 1, timeout: plan.timeout).map(\.id)
      for id in ids {
        for port in plan.peers { await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: port)) }
        for url in plan.trackers { await session.addTracker(id, url: url) }
      }
      mark("added")
    case .idle:
      let torrents = try await library(session, expected: plan.expected ?? 1, timeout: plan.timeout)
      mark("opened", ["torrents": Double(torrents.count), "seeding": Double(torrents.count(where: { $0.activity == .seeding }))])
    case .open:
      let torrents = try await library(session, expected: plan.expected ?? 1, timeout: plan.timeout)
      mark("opened", ["torrents": Double(torrents.count)])
    case .check:
      guard let torrent = try await library(session, expected: 1, timeout: plan.timeout).first else { throw Failure("The library is empty") }
      mark("checkStarted", ["bytes": Double(torrent.totalSize)])
      await session.recheck([torrent.id])
      let progress = try await checked(torrent.id, session, timeout: plan.timeout)
      mark("checked", ["bytes": Double(torrent.totalSize), "progress": progress])
      if progress < 1 { throw Failure("The check found \(Int(progress * 100)) % of the data") }
    case .prepare:
      break
    case .web:
      break
    }
    await stop.wait()
    mark("stopping")
    await session.shutdown()
    mark("stopped")
  }

  // MARK: Steps

  private static func add(_ plan: SubjectPlan, to session: TorrentSession) async throws -> [TorrentID] {
    var ids: [TorrentID] = []
    for path in plan.torrents {
      var options = AddTorrentOptions()
      options.saveDirectory = URL(filePath: plan.downloads)
      if plan.role == .cloud { options.destination = "simulated" }
      ids.append(try await session.add(torrentFile: try Data(contentsOf: URL(filePath: path)), options: options))
    }
    for id in ids {
      for port in plan.peers { await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: port)) }
      for url in plan.trackers { await session.addTracker(id, url: url) }
    }
    return ids
  }

  private static func wantedBytes(_ ids: [TorrentID], _ session: TorrentSession) async -> Int64 {
    var total: Int64 = 0
    for id in ids { total += await session.details(for: id)?.snapshot.wantedSize ?? 0 }
    return total
  }

  /// Waits for the engine's own word that everything arrived, which is exact, rather than looking now and then.
  private static func completion(of ids: [TorrentID], events: AsyncStream<SessionEvent>, stop: StopSignal, timeout: Double) async throws {
    enum Outcome: Sendable { case done, failed(String), timedOut, stopped }
    let waiting = Set(ids)
    let outcome = await withTaskGroup(of: Outcome.self) { group in
      group.addTask {
        var left = waiting
        for await event in events {
          switch event {
          case .completed(let id, _):
            left.remove(id)
            if left.isEmpty { return .done }
          case .failed(let id, let name, let message) where waiting.contains(id): return .failed("\(name): \(message)")
          case .libraryFailed(let message): return .failed(message)
          default: break
          }
        }
        return .failed("The engine ended before the transfer did")
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeout))
        return .timedOut
      }
      group.addTask {
        await stop.wait()
        return .stopped
      }
      let first = await group.next() ?? .timedOut
      group.cancelAll()
      return first
    }
    switch outcome {
    case .done: return
    case .failed(let message): throw Failure(message)
    case .timedOut: throw Failure("It didn't finish within \(Int(timeout)) seconds")
    case .stopped: throw Failure("It was stopped before it finished")
    }
  }

  /// The transfers of an opened library, once all of them are there.
  static func library(_ session: TorrentSession, expected: Int, timeout: Double) async throws -> [TorrentSnapshot] {
    let updates = await session.updates()
    let found = await withTaskGroup(of: [TorrentSnapshot]?.self) { group in
      group.addTask {
        for await update in updates where update.torrents.count >= expected { return update.torrents }
        return nil
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeout))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
    if let found { return found }
    throw Failure("The library didn't have \(expected) transfers within \(Int(timeout)) seconds")
  }

  /// Looks ten times a second until the check is over. Returns how much of the data is there.
  private static func checked(_ id: TorrentID, _ session: TorrentSession, timeout: Double) async throws -> Double {
    let asked = Monotonic.now
    let deadline = asked + UInt64(timeout * 1e9)
    var started = false
    while Monotonic.now < deadline {
      guard let snapshot = await session.details(for: id)?.snapshot else { throw Failure("The transfer is gone") }
      if snapshot.activity == .checking || snapshot.checkProgress != nil {
        started = true
      } else if started {
        return snapshot.progress
      } else if Monotonic.seconds(from: asked, to: Monotonic.now) > 10 {
        // A check shows as soon as `recheck` returns. One that never showed didn't happen, and its time would mean nothing.
        throw Failure("The check didn't begin")
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw Failure("The check didn't end within \(Int(timeout)) seconds")
  }
}

/// "stop" on standard input, or its end: the conductor is done with this process, or has gone away.
final class StopSignal: Sendable {
  private let state = Mutex<(stopped: Bool, waiters: [UUID: CheckedContinuation<Void, Never>])>((false, [:]))

  func listenToStandardInput() {
    let thread = Thread { [self] in
      while let line = readLine(), line != "stop" {}
      stopNow()
    }
    thread.name = "Swirl.stop"
    thread.start()
  }

  func stopNow() {
    let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
      s.stopped = true
      defer { s.waiters = [:] }
      return Array(s.waiters.values)
    }
    for waiter in waiters { waiter.resume() }
  }

  /// Returns once stopped, or when the waiting task is cancelled.
  func wait() async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let now = state.withLock { s -> Bool in
          if s.stopped || Task.isCancelled { return true }
          s.waiters[id] = continuation
          return false
        }
        if now { continuation.resume() }
      }
    } onCancel: {
      let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
      waiter?.resume()
    }
  }
}
