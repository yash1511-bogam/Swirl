import BenchKit
import Foundation
import Synchronization
import TorrentEngine

/// Cloud storage simulated in the measured process: it takes files from first byte to last at the speed of an upload, checks
/// that they arrive in order and whole, and keeps nothing.
final class SimulatedCloud: TorrentDestination {
  struct Totals: Sendable {
    var bytes: Int64 = 0
    var files = 0
    var firstArrival: UInt64?
    var problems: [String] = []
  }

  let rate: Int?
  private let state = Mutex(Totals())

  init(rate: Int?) { self.rate = rate }

  var totals: Totals { state.withLock { $0 } }

  func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink {
    SimulatedSink(path: path, size: size, rate: rate, cloud: self)
  }

  func delete(_ path: [String], size: Int64, place: String?) async throws {}

  func arrived(_ count: Int) {
    let now = Monotonic.now
    state.withLock { totals in
      totals.bytes += Int64(count)
      if totals.firstArrival == nil { totals.firstArrival = now }
    }
  }

  func finished(_ problem: String?) {
    state.withLock { totals in
      totals.files += 1
      if let problem, totals.problems.count < 20 { totals.problems.append(problem) }
    }
  }
}

/// One file on its way to the simulated cloud. Writing waits as long as an upload at `rate` would take.
actor SimulatedSink: TorrentFileSink {
  nonisolated let place: String
  private let size: Int64
  private let rate: Int?
  private let cloud: SimulatedCloud
  private var written: Int64 = 0
  /// When the bytes sent so far have gone at `rate`, on `Monotonic`'s clock.
  private var due: UInt64 = 0

  init(path: [String], size: Int64, rate: Int?, cloud: SimulatedCloud) {
    place = path.joined(separator: "/")
    self.size = size
    self.rate = rate
    self.cloud = cloud
  }

  var start: Int64 { 0 }

  struct TooMuch: LocalizedError {
    var errorDescription: String? { "More bytes than the file has arrived at the simulated cloud." }
  }

  func write(_ data: Data) async throws {
    guard written + Int64(data.count) <= size else { throw TooMuch() }
    written += Int64(data.count)
    cloud.arrived(data.count)
    guard let rate, rate > 0 else { return }
    let now = Monotonic.now
    due = max(due, now) + UInt64(Double(data.count) / Double(rate) * 1e9)
    // Runs ahead by at most a tenth of a second, like a connection's buffer.
    if due > now + 100_000_000 { try await Task.sleep(for: .nanoseconds(Int(due - now - 100_000_000))) }
  }

  func finish() async throws {
    cloud.finished(written == size ? nil : "\(place) ended at \(written) of \(size) bytes")
  }

  func cancel() async {}

  func checkpoint() async -> Data? { nil }
}
