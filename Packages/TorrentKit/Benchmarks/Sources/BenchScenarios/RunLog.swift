import BenchKit
import BenchSwarm
import Foundation

/// What the processes of one run said, as it arrives.
actor RunLog {
  private(set) var marks: [String: ChildEvent] = [:]
  private(set) var stream: String?
  private(set) var swarmReady: ChildEvent?
  /// The swarm's counters, oldest first, and its last word.
  private(set) var swarm: [ChildEvent] = []
  private(set) var swarmDone: ChildEvent?
  private(set) var failure: String?
  private var subjectEnded = false
  private var swarmEnded = false

  func subjectSaid(_ line: String) {
    guard let event = ChildEvent.parse(line) else { return }
    switch event.kind {
    case .mark: if let name = event.name { marks[name] = event }
    case .stream: stream = event.text
    case .failed: failure = failure ?? event.text ?? "The engine's process failed"
    case .ready, .counter, .done: break
    }
  }

  func swarmSaid(_ line: String) {
    guard let event = ChildEvent.parse(line) else { return }
    switch event.kind {
    case .ready: swarmReady = event
    case .counter: if swarm.count < 100_000 { swarm.append(event) }
    case .done: swarmDone = event
    case .failed: failure = failure ?? "Simulated peers: \(event.text ?? "failed")"
    case .mark, .stream: break
    }
  }

  func subjectHasEnded() {
    subjectEnded = true
    if marks["stopped"] == nil, marks["prepared"] == nil, failure == nil { failure = "The engine's process ended unexpectedly" }
  }

  func swarmHasEnded() {
    swarmEnded = true
    if swarmDone == nil, failure == nil { failure = "The simulated peers ended unexpectedly" }
  }

  struct Failed: Error, CustomStringConvertible {
    var description: String
  }

  /// Waits for a mark. Throws once something failed, or after `timeout` seconds.
  func mark(_ name: String, timeout: Double) async throws -> ChildEvent {
    let deadline = Monotonic.now + UInt64(timeout * 1e9)
    while true {
      if let mark = marks[name] { return mark }
      if let failure { throw Failed(description: failure) }
      if subjectEnded { throw Failed(description: "The engine's process ended before “\(name)”") }
      guard Monotonic.now < deadline else { throw Failed(description: "No “\(name)” within \(Int(timeout)) seconds") }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  func streamAddress(timeout: Double) async throws -> String {
    let deadline = Monotonic.now + UInt64(timeout * 1e9)
    while true {
      if let stream { return stream }
      if let failure { throw Failed(description: failure) }
      guard Monotonic.now < deadline, !subjectEnded else { throw Failed(description: "No address to play from") }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  func ready(timeout: Double) async throws -> ChildEvent {
    let deadline = Monotonic.now + UInt64(timeout * 1e9)
    while true {
      if let swarmReady { return swarmReady }
      if let failure { throw Failed(description: failure) }
      guard Monotonic.now < deadline, !swarmEnded else { throw Failed(description: "The simulated peers didn't start") }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  /// Waits until the simulated peers saw the first block go or arrive.
  func firstBlock(timeout: Double) async throws -> UInt64 {
    let deadline = Monotonic.now + UInt64(timeout * 1e9)
    while true {
      let totals = latest
      if let first = totals.firstReceived ?? totals.firstSent { return first }
      if let failure { throw Failed(description: failure) }
      guard Monotonic.now < deadline else { throw Failed(description: "No block went to or from the simulated peers in \(Int(timeout)) seconds") }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  /// What the simulated peers had done when they last said.
  var latest: SwarmTotals { SwarmTotals(values: (swarmDone ?? swarm.last)?.values ?? [:]) }

  /// How many bytes the simulated peers had received or sent at `time`, between the two counters around it.
  func swarmBytes(at time: UInt64, received: Bool) -> Double {
    let points = swarm + (swarmDone.map { [$0] } ?? [])
    func bytes(_ event: ChildEvent) -> Double { event.values?[received ? "received" : "sent"] ?? 0 }
    guard let after = points.firstIndex(where: { $0.time >= time }) else { return points.last.map(bytes) ?? 0 }
    guard after > 0 else { return bytes(points[after]) }
    let a = points[after - 1], b = points[after]
    let span = Double(b.time - a.time)
    guard span > 0 else { return bytes(b) }
    return bytes(a) + (bytes(b) - bytes(a)) * Double(time - a.time) / span
  }
}
