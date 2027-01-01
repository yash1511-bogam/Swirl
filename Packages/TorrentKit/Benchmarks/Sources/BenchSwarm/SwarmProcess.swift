import BenchKit
import Foundation
import Synchronization

/// The simulated peers as a process of their own, so that what they cost is never counted for the client they serve.
///
/// It says on standard output where its peers listen, then how far they got twice a second, and ends when standard input
/// ends or says "stop".
public enum SwarmProcess {
  public static func run(plan: SwarmPlan) throws {
    let swarm = try Swarm(plan: plan)
    swarm.start()
    var values: [String: Double] = ["pieces": Double(swarm.fixture.pieceCount), "size": Double(swarm.fixture.info.totalSize)]
    if let port = swarm.trackerPort { values["trackerPort"] = Double(port) }
    ChildEvent(.ready, values: values, ports: swarm.ports).emit()
    let running = Running()
    let reporter = Thread {
      while running.isOn {
        Monotonic.sleep(seconds: 0.5)
        ChildEvent(.counter, values: swarm.snapshot.values).emit()
      }
    }
    reporter.name = "Swirl.swarm.counters"
    reporter.start()
    while let line = readLine(), line != "stop" {}
    running.stop()
    swarm.stop()
    ChildEvent(.done, values: swarm.snapshot.values).emit()
  }
}

/// A flag one thread clears for others.
final class Running: Sendable {
  private let state = Mutex(true)
  var isOn: Bool { state.withLock { $0 } }
  func stop() { state.withLock { $0 = false } }
}
